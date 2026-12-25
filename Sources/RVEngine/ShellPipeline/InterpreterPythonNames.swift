import Foundation

/// `arguments` with a bare-name first argument (`open(p, 'w')`) replaced by
/// each string literal the program binds that name to, one argument list
/// per literal: every store is a whole statement binding one plain literal
/// (`p = 'a/b.txt'`), and every other mention of the name is a load passed
/// to a call (`open(p)`, `print(p)`). A name stored more than once (`p =
/// 'a.mjs'` … `p = 'b.mjs'`), each a path inside the working folder, reads
/// as a write to each of its literals at every such call, which is never
/// fewer writes than the program makes.
/// Anything else leaves the arguments as they are, so the write stays
/// unresolvable: a store of anything but a literal, a chained or tuple
/// target, a loop, import, parameter, keyword or walrus, `match`/`case`, a
/// star import, `exec`/`eval`/`globals`/`__dict__`/`sys.modules`/
/// `builtins`/`setattr`, or an `os.chdir` that moves a relative path.
func resolvingPythonName(_ arguments: [String], in code: String) -> [[String]] {
    guard let first = arguments.first,
        let name = first.trimmingCharacters(in: .whitespaces).wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/),
        let values = pythonLiteralBindings(String(name.output), in: code)
    else { return [arguments] }
    return values.map { ["'" + $0 + "'"] + arguments.dropFirst() }
}

private func pythonLiteralBindings(_ name: String, in code: String) -> [String]? {
    let masked = maskingLiteralsAndComments(code, language: .python)
    let word = NSRegularExpression.escapedPattern(for: name)
    let rebinding = [
        #"\b(?:exec|eval|globals|locals|vars|setattr|delattr|compile|__import__|chdir|fchdir)\s*\("#,
        #"\b(?:__dict__|__builtins__|builtins|modules|chdir|fchdir)\b"#,
        #"(?m)^\s*(?:match|case)\b"#,
        #"\bimport\s*\*"#,
    ]
    let rebindingName = EngineRegex(
        #"\b(?:for|import|as|global|nonlocal|del|def|class|lambda)\b[^\n:;]*\b"# + word + #"\b"#)
    guard rebinding.allSatisfy({ matches(masked, pattern: $0) == false }),
        rebindingName.isMatched(in: masked, whenBroken: true) == false
    else { return nil }
    // Each store a whole statement; every other mention a load inside a
    // call's parentheses.
    var stores: [Range<String.Index>] = []
    for span in statementSpans(masked) {
        let text = masked[span]
        let mentions = nameMentions(name, in: text)
        guard mentions.isEmpty == false else { continue }
        if let assignment = lastAssignment(text), mentions.contains(where: { $0 < assignment }) {
            guard mentions.count == 1 else { return nil }
            stores.append(span)
            continue
        }
        guard mentions.allSatisfy({ isCallArgumentLoad(at: $0, length: name.count, in: text) }) else { return nil }
    }
    guard stores.isEmpty == false else { return nil }
    var values: [String] = []
    for span in stores {
        guard let value = literalStored(name, span: span, masked: masked, code: code) else { return nil }
        if values.contains(value) == false { values.append(value) }
    }
    // A second store places a path only inside the working folder: every
    // literal relative, with no `~`, `$` or `..` component.
    if stores.count > 1, values.contains(where: { isAbsoluteOrEscaping($0) }) { return nil }
    return values
}

private func isAbsoluteOrEscaping(_ path: String) -> Bool {
    path.hasPrefix("/") || path.hasPrefix("~") || path.contains("$")
        || path.split(separator: "/").contains("..")
}

/// The plain literal one whole-statement store binds `name` to, or nil.
private func literalStored(_ name: String, span: Range<String.Index>, masked: String, code: String) -> String? {
    let word = NSRegularExpression.escapedPattern(for: name)
    // The mask keeps every UTF-16 offset, so the span reads the same text.
    let lower = masked.utf16.distance(from: masked.startIndex, to: span.lowerBound)
    let upper = masked.utf16.distance(from: masked.startIndex, to: span.upperBound)
    let units = Array(code.utf16)
    guard units.count == masked.utf16.count, upper <= units.count,
        let slice = String(decoding: units[lower..<upper], as: UTF16.self) as String?
    else { return nil }
    let original = slice.trimmingCharacters(in: .whitespaces)
    let literal = #"^"# + word + #"\s*=\s*(?:'([^'"\\\n]*)'|"([^'"\\\n]*)")$"#
    let found: NSTextCheckingResult?
    do {
        found = try EngineRegex(literal).firstMatch(in: original)
    } catch {
        // swallow: no literal value is proven, so the name stays unknown
        return nil
    }
    guard let match = found else { return nil }
    for group in 1...2 {
        if let range = Range(match.range(at: group), in: original) {
            let value = String(original[range])
            return value.isEmpty ? nil : value
        }
    }
    return nil
}

/// Where `name` is mentioned in a masked statement as a name of its own:
/// not part of a longer name, and not an attribute (`x.name`).
private func nameMentions(_ name: String, in text: Substring) -> [String.Index] {
    var found: [String.Index] = []
    var index = text.startIndex
    func isNameChar(_ char: Character) -> Bool { char == "_" || char.isLetter || char.isNumber }
    while let range = text[index...].range(of: name) {
        let before = range.lowerBound > text.startIndex ? text[text.index(before: range.lowerBound)] : " "
        let after = range.upperBound < text.endIndex ? text[range.upperBound] : " "
        if isNameChar(before) == false, before != ".", isNameChar(after) == false { found.append(range.lowerBound) }
        index = range.upperBound
    }
    return found
}

/// The last top-level assignment operator of a statement (`=`, `+=`,
/// `:=` at any depth; not `==`, `<=`, `>=`, `!=`): every name left of it is
/// a target, so a chained `x = p = v` stores `p` too.
private func lastAssignment(_ statement: Substring) -> String.Index? {
    var depth = 0
    var previous: Character = " "
    var found: String.Index?
    var index = statement.startIndex
    while index < statement.endIndex {
        let char = statement[index]
        let next = statement.index(after: index) < statement.endIndex ? statement[statement.index(after: index)] : " "
        if "([{".contains(char) { depth += 1 }
        if ")]}".contains(char) { depth = max(0, depth - 1) }
        if char == "=", next != "=", "=<>!".contains(previous) == false, depth == 0 || previous == ":" {
            found = index
        }
        previous = char
        index = statement.index(after: index)
    }
    return found
}

/// A mention inside a call's parentheses (`open(p)`, `f(x, p)`), read as a
/// value: not a keyword name (`f(p=…)`), a walrus (`(p := …)`), a
/// subscript or attribute target, or a bare statement.
private func isCallArgumentLoad(at position: String.Index, length: Int, in text: Substring) -> Bool {
    var openers: [(Character, String.Index)] = []
    var index = text.startIndex
    while index < position {
        let char = text[index]
        if "([{".contains(char) { openers.append((char, index)) }
        if ")]}".contains(char), openers.isEmpty == false { openers.removeLast() }
        index = text.index(after: index)
    }
    guard let (opener, at) = openers.last, opener == "(" else { return false }
    // A call: the paren follows a name or a closing bracket.
    var before = at
    while before > text.startIndex {
        before = text.index(before: before)
        if text[before] == " " || text[before] == "\t" { continue }
        guard text[before] == "_" || text[before].isLetter || text[before].isNumber || ")]".contains(text[before])
        else { return false }
        break
    }
    guard at > text.startIndex else { return false }
    let end = text.index(position, offsetBy: length)
    let rest = text[end...].drop(while: { $0 == " " || $0 == "\t" })
    if rest.hasPrefix(":=") || rest.hasPrefix("[") || rest.hasPrefix(".") { return false }
    if rest.hasPrefix("="), rest.hasPrefix("==") == false { return false }
    return true
}

/// Statement ranges of masked Python: split on newline and `;` outside
/// brackets.
private func statementSpans(_ masked: String) -> [Range<String.Index>] {
    var spans: [Range<String.Index>] = []
    var depth = 0
    var start = masked.startIndex
    var index = masked.startIndex
    while index < masked.endIndex {
        let char = masked[index]
        if "([{".contains(char) { depth += 1 }
        if ")]}".contains(char) { depth = max(0, depth - 1) }
        if depth == 0, char == "\n" || char == ";" {
            spans.append(start..<index)
            start = masked.index(after: index)
        }
        index = masked.index(after: index)
    }
    spans.append(start..<masked.endIndex)
    return spans
}
