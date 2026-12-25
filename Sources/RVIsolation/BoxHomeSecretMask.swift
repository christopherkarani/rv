import Foundation

/// Secrets inside the values of copied MCP and Codex settings, which the
/// key-name filter in ``BoxHomeStaging`` does not see: a secret-named key
/// inside a TOML inline table (`env = { API_KEY = "…" }`,
/// `http_headers = { Authorization = "…" }`), the value after a secret
/// flag in a server's arguments (`--api-key X`, `--token=X`, `--header
/// "Authorization: Bearer X"`), and token-like query parameters in a URL
/// (`?token=…`). Each is replaced with ``masked``; a `${VAR}` or `$VAR`
/// reference stays, since the box's own environment fills it.
enum BoxHomeSecretMask {
    static let masked = "rv-masked"

    /// A flag whose value is a secret: `--api-key`, `--token`,
    /// `--client-secret`, `--password` (with or without `=value`).
    static func isSecretFlag(_ argument: String) -> Bool {
        guard argument.hasPrefix("-") else { return false }
        var name = Substring(argument).drop { $0 == "-" }
        if let equals = name.firstIndex(of: "=") { name = name[..<equals] }
        let lower = name.lowercased()
        guard lower.isEmpty == false else { return false }
        return ["key", "token", "secret", "password", "passwd", "credential"].contains { lower.contains($0) }
    }

    /// A query parameter name that carries a secret.
    static func isSecretParameter(_ name: String) -> Bool {
        let lower = name.lowercased()
        return ["key", "token", "secret", "password", "passwd", "credential", "auth", "sig"].contains { lower.contains($0) }
    }

    /// `arguments` with every secret flag's value masked, and how many.
    static func arguments(_ arguments: [String]) -> ([String], Int) {
        var out = arguments
        var count = 0
        var index = 0
        while index < out.count {
            let argument = out[index]
            if isSecretFlag(argument), let equals = argument.firstIndex(of: "=") {
                let value = String(argument[argument.index(after: equals)...])
                if value.isEmpty == false, BoxHomeStaging.isReference(value) == false {
                    out[index] = String(argument[...equals]) + masked
                    count += 1
                }
            } else if isSecretFlag(argument), index + 1 < out.count, out[index + 1].hasPrefix("-") == false {
                if BoxHomeStaging.isReference(out[index + 1]) == false {
                    out[index + 1] = masked
                    count += 1
                }
                index += 1
            } else if argument == "--header" || argument == "-H", index + 1 < out.count {
                let (header, hidden) = headerArgument(out[index + 1])
                out[index + 1] = header
                count += hidden
                index += 1
            } else {
                let (rewritten, hidden) = url(argument)
                out[index] = rewritten
                count += hidden
            }
            index += 1
        }
        return (out, count)
    }

    /// `Name: value` with the value masked when the name is secret-shaped.
    static func headerArgument(_ text: String) -> (String, Int) {
        guard let colon = text.firstIndex(of: ":") else { return (text, 0) }
        let name = text[..<colon].trimmingCharacters(in: .whitespaces)
        let value = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        guard BoxHomeStaging.secretName(name), value.isEmpty == false, containsOnlyReferences(value) == false else {
            return (text, 0)
        }
        return ("\(name): \(masked)", 1)
    }

    /// `Bearer ${TOKEN}`: every word a reference but a scheme word.
    private static func containsOnlyReferences(_ value: String) -> Bool {
        let words = value.split(separator: " ").map(String.init)
        return words.contains { BoxHomeStaging.isReference($0) }
            && words.allSatisfy { BoxHomeStaging.isReference($0) || $0.allSatisfy(\.isLetter) }
    }

    /// `text` with token-like query parameters of a URL masked.
    static func url(_ text: String) -> (String, Int) {
        guard text.contains("://"), let question = text.firstIndex(of: "?") else { return (text, 0) }
        let fragmentStart = text[question...].firstIndex(of: "#") ?? text.endIndex
        let query = text[text.index(after: question)..<fragmentStart]
        var count = 0
        let parts = query.split(separator: "&", omittingEmptySubsequences: false).map { part -> String in
            guard let equals = part.firstIndex(of: "=") else { return String(part) }
            let name = String(part[..<equals])
            let value = String(part[part.index(after: equals)...])
            guard isSecretParameter(name), value.isEmpty == false, BoxHomeStaging.isReference(value) == false else {
                return String(part)
            }
            count += 1
            return "\(name)=\(masked)"
        }
        guard count > 0 else { return (text, 0) }
        return (String(text[...question]) + parts.joined(separator: "&") + String(text[fragmentStart...]), count)
    }

    /// An MCP server entry of `.mcp.json`'s shape with its arguments and
    /// URL masked.
    static func server(_ server: [String: Any]) -> ([String: Any], Int) {
        var server = server
        var count = 0
        if let arguments = server["args"] as? [String] {
            let (masked, hidden) = Self.arguments(arguments)
            server["args"] = masked
            count += hidden
        }
        for field in ["url", "serverUrl", "httpUrl"] {
            guard let text = server[field] as? String else { continue }
            let (masked, hidden) = url(text)
            server[field] = masked
            count += hidden
        }
        return (server, count)
    }

    // MARK: Codex's config.toml

    /// One `key = value` line with secrets in its value masked: an inline
    /// table loses its secret-named keys, an array of strings is read as
    /// arguments, a string as a URL. Nil when there was nothing to mask.
    static func tomlLine(_ line: String) -> (String, Int)? {
        guard CodexConfigFile.tomlKey(line.trimmingCharacters(in: .whitespaces)) != nil,
            let equals = line.firstIndex(of: "=")
        else { return nil }
        let head = line[...equals]
        let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        guard let result = tomlValue(value), result.1 > 0 else { return nil }
        return ("\(head) \(result.0)", result.1)
    }

    /// A TOML value with secrets masked, or nil when it is not read.
    static func tomlValue(_ value: String) -> (String, Int)? {
        if value.hasPrefix("{") {
            guard let close = matchingClose(value), let entries = topLevelItems(value, close: close) else { return nil }
            var kept: [String] = []
            var count = 0
            for entry in entries {
                guard let equals = firstTopLevelEquals(entry) else {
                    kept.append(entry)
                    continue
                }
                let key = entry[..<equals].trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                let inner = entry[entry.index(after: equals)...].trimmingCharacters(in: .whitespaces)
                if BoxHomeStaging.secretName(key), isReferenceString(inner) == false {
                    count += 1
                    continue
                }
                if let result = tomlValue(inner), result.1 > 0 {
                    kept.append("\(entry[..<equals].trimmingCharacters(in: .whitespaces)) = \(result.0)")
                    count += result.1
                } else {
                    kept.append(entry.trimmingCharacters(in: .whitespaces))
                }
            }
            let rest = value[value.index(after: close)...]
            return ((kept.isEmpty ? "{}" : "{ " + kept.joined(separator: ", ") + " }") + rest, count)
        }
        if value.hasPrefix("[") {
            guard let close = matchingClose(value), let items = topLevelItems(value, close: close) else { return nil }
            let strings = items.map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.isEmpty == false }
            let decoded = strings.compactMap(stringValue)
            guard decoded.count == strings.count else { return nil }
            let (masked, count) = arguments(decoded)
            guard count > 0 else { return (value, 0) }
            let rest = value[value.index(after: close)...]
            return ("[" + masked.map(CodexConfigFile.tomlString).joined(separator: ", ") + "]" + rest, count)
        }
        if let text = stringValue(leadingString(value)) {
            let (masked, count) = url(text)
            guard count > 0 else { return (value, 0) }
            return (CodexConfigFile.tomlString(masked) + value.dropFirst(leadingString(value).count), count)
        }
        return nil
    }

    private static func isReferenceString(_ value: String) -> Bool {
        stringValue(value).map { BoxHomeStaging.isReference($0) } ?? false
    }

    /// The index of the bracket closing the one `text` starts with,
    /// strings skipped.
    private static func matchingClose(_ text: String) -> String.Index? {
        var depth = 0
        var quote: Character?
        var escaped = false
        for index in text.indices {
            let character = text[index]
            if let open = quote {
                if escaped { escaped = false } else if character == "\\" && open == "\"" { escaped = true } else if character == open { quote = nil }
                continue
            }
            switch character {
            case "\"", "'": quote = character
            case "{", "[": depth += 1
            case "}", "]":
                depth -= 1
                if depth == 0 { return index }
            default: break
            }
        }
        return nil
    }

    /// A one-line TOML array of strings (`["-y", "pkg"]`) as its strings;
    /// nil for any other value.
    static func stringArray(_ value: String) -> [String]? {
        let value = value.trimmingCharacters(in: .whitespaces)
        guard value.hasPrefix("["), let close = matchingClose(value), let items = topLevelItems(value, close: close) else {
            return nil
        }
        let strings = items.map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.isEmpty == false }
        let decoded = strings.compactMap(stringValue)
        return decoded.count == strings.count ? decoded : nil
    }

    /// Whether `text` leaves a `[` or `{` open outside strings: a TOML value
    /// that goes on over the next lines.
    static func opensValue(_ text: String) -> Bool {
        var depth = 0
        var quote: Character?
        var escaped = false
        for character in text {
            if let open = quote {
                if escaped { escaped = false } else if character == "\\" && open == "\"" { escaped = true } else if character == open { quote = nil }
                continue
            }
            switch character {
            case "\"", "'": quote = character
            case "{", "[": depth += 1
            case "}", "]": depth -= 1
            case "#": return depth > 0
            default: break
            }
        }
        return depth > 0
    }

    /// `line` without a `#` comment outside strings.
    static func uncommented(_ line: String) -> String {
        var quote: Character?
        var escaped = false
        for index in line.indices {
            let character = line[index]
            if let open = quote {
                if escaped { escaped = false } else if character == "\\" && open == "\"" { escaped = true } else if character == open { quote = nil }
                continue
            }
            if character == "\"" || character == "'" { quote = character } else if character == "#" { return String(line[..<index]) }
        }
        return line
    }

    /// The comma-separated items between the first bracket and `close`.
    private static func topLevelItems(_ text: String, close: String.Index) -> [String]? {
        let body = text[text.index(after: text.startIndex)..<close]
        var items: [String] = []
        var current = ""
        var depth = 0
        var quote: Character?
        var escaped = false
        for character in body {
            if let open = quote {
                current.append(character)
                if escaped { escaped = false } else if character == "\\" && open == "\"" { escaped = true } else if character == open { quote = nil }
                continue
            }
            switch character {
            case "\"", "'": quote = character
            case "{", "[": depth += 1
            case "}", "]": depth -= 1
            case "," where depth == 0:
                items.append(current)
                current = ""
                continue
            default: break
            }
            current.append(character)
        }
        guard quote == nil, depth == 0 else { return nil }
        if current.trimmingCharacters(in: .whitespaces).isEmpty == false { items.append(current) }
        return items
    }

    private static func firstTopLevelEquals(_ entry: String) -> String.Index? {
        var quote: Character?
        for index in entry.indices {
            let character = entry[index]
            if let open = quote {
                if character == open { quote = nil }
                continue
            }
            if character == "\"" || character == "'" { quote = character } else if character == "=" { return index }
        }
        return nil
    }

    /// The quoted string `value` starts with, quotes included, or "".
    private static func leadingString(_ value: String) -> String {
        guard let open = value.first, open == "\"" || open == "'" else { return "" }
        var escaped = false
        for index in value.indices.dropFirst() {
            let character = value[index]
            if escaped { escaped = false; continue }
            if character == "\\" && open == "\"" { escaped = true; continue }
            if character == open { return String(value[...index]) }
        }
        return ""
    }

    /// A TOML basic or literal string's text, or nil when it holds an escape
    /// TOML does not have.
    static func stringValue(_ token: String) -> String? {
        guard token.count >= 2, let open = token.first, open == "\"" || open == "'", token.last == open else { return nil }
        let body = token.dropFirst().dropLast()
        guard open == "\"" else { return String(body) }
        var out = ""
        var escaped = false
        var rest = body
        while let character = rest.popFirst() {
            if escaped {
                switch character {
                case "n": out.append("\n")
                case "t": out.append("\t")
                case "r": out.append("\r")
                case "b": out.append("\u{08}")
                case "f": out.append("\u{0C}")
                case "e": out.append("\u{1B}")
                case "u", "U":
                    let digits = rest.prefix(character == "u" ? 4 : 8)
                    guard digits.count == (character == "u" ? 4 : 8), digits.allSatisfy(\.isHexDigit),
                        let scalar = UInt32(digits, radix: 16).flatMap(Unicode.Scalar.init)
                    else { return nil }
                    out.unicodeScalars.append(scalar)
                    rest = rest.dropFirst(digits.count)
                case "\"", "\\": out.append(character)
                default: return nil
                }
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else {
                out.append(character)
            }
        }
        return escaped ? nil : out
    }
}
