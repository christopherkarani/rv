import Foundation

/// `arguments` with a bare-name first argument (`open(p, 'w')`) replaced by
/// the string literal the program binds that name to, when it binds it
/// exactly once, at statement level, to a plain literal (`p = 'a/b.txt'`).
/// Anything else that may rebind the name (a second assignment, a loop,
/// an import, a parameter, tuple unpacking, `exec`/`globals`) leaves the
/// arguments as they are, so the write stays unresolvable.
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
        #"\b(?:exec|eval|globals|locals|vars|setattr|compile)\s*\("#,
        #"\b(?:for|import|as|global|nonlocal|del|def|class|lambda)\b[^\n:;]*\b"# + word + #"\b"#,
    ]
    guard rebinding.allSatisfy({ matches(masked, pattern: $0) == false }) else { return nil }
    // Every statement that assigns at bracket depth 0 with the name on its
    // left side binds it; there must be exactly one, and it a literal.
    let statements = statementSpans(masked)
    var bindings: [Range<String.Index>] = []
    for span in statements {
        let text = masked[span]
        guard let target = assignmentTarget(text) else { continue }
        if matches(String(target), pattern: #"\b"# + word + #"\b"#) { bindings.append(span) }
    }
    guard bindings.count == 1, let span = bindings.first else { return nil }
    // The mask keeps every UTF-16 offset, so the span reads the same text.
    let lower = masked.utf16.distance(from: masked.startIndex, to: span.lowerBound)
    let upper = masked.utf16.distance(from: masked.startIndex, to: span.upperBound)
    let units = Array(code.utf16)
    guard units.count == masked.utf16.count, upper <= units.count,
        let slice = String(utf16CodeUnits: Array(units[lower..<upper]), count: upper - lower) as String?
    else { return nil }
    let original = slice.trimmingCharacters(in: .whitespaces)
    let literal = #"^"# + word + #"\s*=\s*(?:'([^'"\\\n]*)'|"([^'"\\\n]*)")$"#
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

/// The text left of a statement's top-level assignment (`=`, `+=`, `:=`,
/// not `==`, `<=`, `>=`, `!=`), or nil when it assigns nothing.
private func assignmentTarget(_ statement: Substring) -> Substring? {
    var depth = 0
    var previous: Character = " "
    var index = statement.startIndex
    while index < statement.endIndex {
        let char = statement[index]
        let next = statement.index(after: index) < statement.endIndex ? statement[statement.index(after: index)] : " "
        if "([{".contains(char) { depth += 1 }
        if ")]}".contains(char) { depth = max(0, depth - 1) }
        if char == "=", next != "=", "=<>!".contains(previous) == false {
            // `:=` binds at any depth (`if (p := x)`).
            if depth == 0 || previous == ":" { return statement[statement.startIndex..<index] }
        }
        previous = char
        index = statement.index(after: index)
    }
    return nil
}
