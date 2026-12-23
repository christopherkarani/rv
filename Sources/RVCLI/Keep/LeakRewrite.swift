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
        guard token.isEmpty == false, occurrences(of: token, in: line) == 1 else { return nil }
        switch language {
        case .dotenv: return dotenv(line, token)
        case .json: return literal(line, token, quotes: ["\""], with: "\"${\(name)}\"").map { Rewritten(line: $0, name: name) }
        case .yaml: return yaml(line, token, name).map { Rewritten(line: $0, name: name) }
        case .javascript:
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
        let close = line.index(after: range.upperBound)
        if close < line.endIndex, line[close] == quote { return nil }
        return String(line[..<open]) + code + String(line[close...])
    }

    /// Python: `import os` at the start of a line. Swift: Foundation or a
    /// framework that re-exports it.
    static func importsModule(_ file: String, python: Bool) -> Bool {
        KeyScan.lines(file).contains { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            if python {
                return line == "import os" || line.hasPrefix("import os ") || line.hasPrefix("import os,")
                    || line.hasPrefix("import os#")
            }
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
