import Foundation

/// `arguments` with a bare-name first argument (`open(p, 'w')`) replaced by
/// the string literal the program binds that name to, when it binds it
/// exactly once, as a whole statement, to one plain literal (`p = 'a/b.txt'`)
/// and every other mention of the name is a load passed to a call
/// (`open(p)`, `print(p)`). Anything else leaves the arguments as they are,
/// so the write stays unresolvable: a second store, a chained or tuple
/// target, a loop, import, parameter, keyword or walrus, `match`/`case`,
/// a star import, `exec`/`eval`/`globals`/`__dict__`/`sys.modules`/
/// `builtins`/`setattr`, or an `os.chdir` that moves a relative path.
func resolvingPythonName(_ arguments: [String], in code: String) -> [String] {
    guard let first = arguments.first,
        let name = first.trimmingCharacters(in: .whitespaces).wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/),
        let value = pythonLiteralBinding(String(name.output), in: code)
    else { return arguments }
    return ["'" + value + "'"] + arguments.dropFirst()
}

private func pythonLiteralBinding(_ name: String, in code: String) -> String? {
    let masked = maskingLiteralsAndComments(code, language: .python)
    let word = NSRegularExpression.escapedPattern(for: name)
    let rebinding = [
        #"\b(?:exec|eval|globals|locals|vars|setattr|delattr|compile|__import__|chdir|fchdir)\s*\("#,
        #"\b(?:__dict__|__builtins__|builtins|modules|chdir|fchdir)\b"#,
        #"(?m)^\s*(?:match|case)\b"#,
        #"\bimport\s*\*"#,
        #"\b(?:for|import|as|global|nonlocal|del|def|class|lambda)\b[^\n:;]*\b"# + word + #"\b"#,
    ]
    guard rebinding.allSatisfy({ matches(masked, pattern: $0) == false }) else { return nil }
    // One store, as a whole statement; every other mention a load inside a
    // call's parentheses.
    var store: Range<String.Index>?
    for span in statementSpans(masked) {
        let text = masked[span]
        let mentions = nameMentions(name, in: text)
        guard mentions.isEmpty == false else { continue }
        if let assignment = lastAssignment(text), mentions.contains(where: { $0 < assignment }) {
            guard store == nil, mentions.count == 1 else { return nil }
            store = span
            continue
        }
        guard mentions.allSatisfy({ isCallArgumentLoad(at: $0, length: name.count, in: text) }) else { return nil }
    }
    guard let span = store else { return nil }
    // The mask keeps every UTF-16 offset, so the span reads the same text.
    let lower = masked.utf16.distance(from: masked.startIndex, to: span.lowerBound)
    let upper = masked.utf16.distance(from: masked.startIndex, to: span.upperBound)
    let units = Array(code.utf16)
    guard units.count == masked.utf16.count, upper <= units.count,
        let slice = String(utf16CodeUnits: Array(units[lower..<upper]), count: upper - lower) as String?
    else { return nil }
    let original = slice.trimmingCharacters(in: .whitespaces)
    let literal = #"^"# + word + #"\s*=\s*(?:'([^'"\\\n]*)'|"([^'"\\\n]*)")$"#
    // swallow: no regex means no literal value is proven, so the name stays unknown
    guard let regex = try? NSRegularExpression(pattern: literal),
        let match = regex.firstMatch(in: original, range: NSRange(original.startIndex..., in: original))
    else { return nil }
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
