import Foundation
import enum RVDomain.PathText

/// The languages the commit check can rewrite a leaked key's line in.
/// Any other file gets no offer and today's stop.
enum LeakLanguage: Sendable, Equatable {
    case dotenv
    case json
    case yaml
    case javascript
    case python
    case swift

    init?(path: String) {
        let file = PathText.lastComponent(path)
        let ext = PathText.pathExtension(file).lowercased()
        if file == ".env" || file.hasPrefix(".env.") || ext == "env" {
            self = .dotenv
            return
        }
        switch ext {
        case "json": self = .json
        case "yml", "yaml": self = .yaml
        case "ts", "tsx", "js", "jsx", "mjs", "cjs", "mts", "cts": self = .javascript
        case "py": self = .python
        case "swift": self = .swift
        default: return nil
        }
    }
}

/// One line rewritten to read the key from the environment, where
/// `rv run` puts a stand-in. Pure. Only the plain forms are rewritten: the
/// key alone in one string literal (or a `.env` value); anything else is
/// nil, and the commit check keeps today's stop.
enum LeakRewrite {
    struct Rewritten: Sendable, Equatable {
        var line: String
        /// The variable the new line reads, which rv keeps the key under.
        var name: String
    }

    /// `line` with `token` replaced, reading `name` (a `.env` line reads its own variable).
    static func rewrite(line: String, token: String, name: String, language: LeakLanguage, file: String)
        -> Rewritten?
    {
        guard token.isEmpty == false, occurrences(of: token, in: line) == 1,
              insideLongString(line, language: language, file: file) == false else { return nil }
        switch language {
        case .dotenv: return dotenv(line, token)
        case .json: return literal(line, token, quotes: ["\""], with: "\"${\(name)}\"").map { Rewritten(line: $0, name: name) }
        case .yaml: return yaml(line, token, name).map { Rewritten(line: $0, name: name) }
        case .javascript:
            guard takesExpression(line, token, file: file) else { return nil }
            return literal(line, token, quotes: ["\"", "'", "`"], with: "process.env.\(name)")
                .map { Rewritten(line: $0, name: name) }
        case .python:
            guard importsModule(file, python: true) else { return nil }
            return literal(line, token, quotes: ["\"", "'"], with: "os.environ[\"\(name)\"]")
                .map { Rewritten(line: $0, name: name) }
        case .swift:
            guard importsModule(file, python: false) else { return nil }
            return literal(line, token, quotes: ["\""], with: "(ProcessInfo.processInfo.environment[\"\(name)\"] ?? \"\")")
                .map { Rewritten(line: $0, name: name) }
        }
    }

    /// `KEY=value`, `export KEY="value"`, `KEY='value' # note` → `KEY=` (the
    /// name stays; `rv run` supplies the value). The variable is the line's own.
    static func dotenv(_ line: String, _ token: String) -> Rewritten? {
        let indent = line.prefix { $0 == " " || $0 == "\t" }
        var body = line.dropFirst(indent.count)
        var export = ""
        if body.hasPrefix("export "), let rest = Optional(body.dropFirst(7)) {
            export = "export "
            body = rest.drop { $0 == " " }
        }
        guard let equals = body.firstIndex(of: "=") else { return nil }
        let key = String(body[..<equals])
        guard isVariable(key) else { return nil }
        var value = body[body.index(after: equals)...]
        var tail = ""
        for quote in ["\"", "'"] where value.hasPrefix(quote) {
            value = value.dropFirst()
            guard value.hasPrefix(token), value.dropFirst(token.count).hasPrefix(quote) else { return nil }
            tail = String(value.dropFirst(token.count + 1))
            value = value.prefix(token.count)
        }
        if tail.isEmpty, value.hasPrefix(token) {
            tail = String(value.dropFirst(token.count))
            value = value.prefix(token.count)
        }
        guard value == token else { return nil }
        let trimmed = tail.drop { $0 == " " || $0 == "\t" }
        guard trimmed.isEmpty || (trimmed.hasPrefix("#") && tail.first.map { $0 == " " || $0 == "\t" } == true) else {
            return nil
        }
        return Rewritten(line: "\(indent)\(export)\(key)=\(tail)", name: key)
    }

    /// `key: value`, `key: "value"`, `- 'value'` → `"${NAME}"`.
    static func yaml(_ line: String, _ token: String, _ name: String) -> String? {
        if let quoted = literal(line, token, quotes: ["\"", "'"], with: "\"${\(name)}\"") { return quoted }
        guard let range = line.range(of: token) else { return nil }
        let before = line[..<range.lowerBound]
        let after = line[range.upperBound...]
        guard before.hasSuffix(": ") || before.hasSuffix("- ") else { return nil }
        let rest = after.drop { $0 == " " }
        guard rest.isEmpty || (rest.hasPrefix("#") && after.hasPrefix(" ")) else { return nil }
        return String(before) + "\"${\(name)}\"" + String(after)
    }

    /// The one string literal holding exactly `token`, replaced by `code`.
    /// Not when the literal is part of a longer quote run (`"""`), a prefix
    /// string (`f"…"`, `b'…'`), or escaped.
    static func literal(_ line: String, _ token: String, quotes: [Character], with code: String) -> String? {
        guard let range = line.range(of: token), range.lowerBound > line.startIndex, range.upperBound < line.endIndex
        else { return nil }
        let open = line.index(before: range.lowerBound)
        let quote = line[open]
        guard quotes.contains(quote), line[range.upperBound] == quote else { return nil }
        if open > line.startIndex {
            let previous = line[line.index(before: open)]
            if previous == quote || previous == "\\" || previous.isLetter || previous.isNumber || previous == "_" {
                return nil
            }
        }
        // Inside an interpolation (`"\(…)"`, `` `${…}` ``) the quotes nest: leave it.
        let before = line[..<open]
        if before.contains("\\(") || before.contains("${") { return nil }
        // Inside another string (`'curl -H "…"'`) the code would be text.
        if endsInsideQuote(before, quotes: quotes) { return nil }
        let close = line.index(after: range.upperBound)
        if close < line.endIndex, line[close] == quote { return nil }
        return String(line[..<open]) + code + String(line[close...])
    }

    /// `text` leaves one of `quotes` open. An apostrophe in a comment counts
    /// too: when in doubt the line gets no offer.
    static func endsInsideQuote(_ text: Substring, quotes: [Character]) -> Bool {
        var open: Character?
        var escaped = false
        for character in text {
            if escaped {
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if let quote = open {
                if character == quote { open = nil }
            } else if quotes.contains(character) {
                open = character
            }
        }
        return open != nil
    }

    /// `line` sits in a string opened on an earlier line: a JavaScript
    /// template, or `"""` in Python and Swift.
    static func insideLongString(_ line: String, language: LeakLanguage, file: String) -> Bool {
        let marks: [String]
        switch language {
        case .dotenv, .json, .yaml: return false
        case .javascript: marks = ["`"]
        case .python: marks = ["\"\"\"", "'''"]
        case .swift: marks = ["\"\"\""]
        }
        var rest = file[...]
        while line.isEmpty == false, let found = rest.range(of: line) {
            let before = file[..<found.lowerBound]
            let escaped = before.replacing("\\\\", with: "").replacing("\\`", with: "")
            if marks.contains(where: { occurrences(of: $0, in: String(escaped)).isMultiple(of: 2) == false }) {
                return true
            }
            rest = rest[found.upperBound...]
        }
        return false
    }

    /// JavaScript only: false where a string may stand but an expression may
    /// not, so the new line would not parse or would mean something else: an
    /// object key, and in a file with JSX an attribute or text between tags.
    static func takesExpression(_ line: String, _ token: String, file: String) -> Bool {
        guard let range = line.range(of: token) else { return false }
        let before = line[..<range.lowerBound].dropLast()
        let head = before.trimmingCharacters(in: .whitespaces)
        let tail = line[range.upperBound...].dropFirst().trimmingCharacters(in: .whitespaces)
        if tail.hasPrefix(":"), head.isEmpty || head.hasSuffix("{") || head.hasSuffix(",") { return false }
        guard file.contains("</") || file.contains("/>") else { return true }
        if head.hasSuffix(">") { return head.hasSuffix("=>") }
        guard head.hasSuffix("="), head.hasSuffix("==") == false else { return true }
        // `apiKey="…"`, or `apiKey = "…"` with nothing to say it is code.
        let left = head.dropLast().trimmingCharacters(in: .whitespaces)
        let spaced = before.last?.isWhitespace == true
        let bare = left.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        return spaced && bare == false && left.contains("<") == false
    }

    /// Python: `import os` at the start of a line. Swift: Foundation or a
    /// framework that re-exports it.
    static func importsModule(_ file: String, python: Bool) -> Bool {
        KeyScan.lines(file).contains { raw in
            if python {
                // Indented, it runs only inside that block, if at all.
                let line = raw.trimmingCharacters(in: .newlines)
                guard line.first?.isWhitespace != true else { return false }
                return line.trimmingCharacters(in: .whitespaces) == "import os" || line.hasPrefix("import os ") || line.hasPrefix("import os,")
                    || line.hasPrefix("import os#")
            }
            let line = raw.trimmingCharacters(in: .whitespaces)
            return ["Foundation", "SwiftUI", "AppKit", "UIKit"].contains { module in
                line == "import \(module)" || line.hasPrefix("@preconcurrency import \(module)")
            }
        }
    }

    static func occurrences(of token: String, in line: String) -> Int {
        var count = 0
        var rest = line[...]
        while let found = rest.range(of: token) {
            count += 1
            rest = rest[found.upperBound...]
        }
        return count
    }

    static func isVariable(_ name: String) -> Bool {
        guard let first = name.utf8.first, first == UInt8(ascii: "_") || (65...90).contains(first) || (97...122).contains(first)
        else { return false }
        return name.utf8.allSatisfy(KeyFingerprint.alnumUnderscore)
    }
}
