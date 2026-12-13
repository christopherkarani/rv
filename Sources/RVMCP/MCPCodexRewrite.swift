import Foundation
import RVDomain

/// `rv mcp add` for Codex: points one `[mcp_servers.NAME]` table in
/// `config.toml` at rv's gateway by editing that table's text alone, so
/// every other line, comment and key in the file stays byte for byte.
/// The rewrite is checked by parsing the result: the server must now run
/// rv, and every other server and top-level key must read as before.
/// Pure: text in, text out.
enum MCPCodexRewrite {
    /// What rv replaced, for undo: the server's tables as they were, and
    /// as rv wrote them. Undo puts `original` back only while the file
    /// still holds `written` exactly once.
    struct Block: Sendable, Equatable {
        var original: String
        var written: String
    }

    /// Keys of the server's own table that rv replaces or drops: how it
    /// launched, and the values it read at launch. rv's gateway launches
    /// the server from mcp.json, with its keys from the Keychain, so these
    /// no longer belong in Codex's file. Everything else (enabled,
    /// timeouts, tool lists) stays.
    static let launchKeys: Set<String> = [
        "command", "args", "env", "env_vars", "cwd", "url", "bearer_token", "bearer_token_env_var",
        "http_headers", "env_http_headers", "transport", "type",
    ]

    /// Subtables of the server rv drops with the launch keys.
    static let launchSubtables: Set<String> = ["env", "http_headers", "env_http_headers"]

    /// The `keyPath` of a Codex record in rv's setup manifest: its
    /// `original` and `written` hold the table text (`text`) and the entry
    /// as JSON (`entry`), for display.
    static let recordKeyPath = ["#toml", "mcp_servers"]

    /// A parsed TOML value as JSON, for display and the manifest.
    static func json(_ value: TOMLValue) -> JSONValue {
        switch value {
        case .string(let text): .string(text)
        case .array(let items): .array(items.map(json))
        case .table(let table):
            // Launch keys first, as a person reads an entry; the rest sorted.
            .object(table.keys.sorted { first, second in
                let order = ["command", "args", "url"]
                return (order.firstIndex(of: first) ?? order.count, first) < (order.firstIndex(of: second) ?? order.count, second)
            }.reduce(into: JSONObject()) { object, key in object[key] = table[key].map(json) })
        case .other(let raw): raw == "true" ? .bool(true) : raw == "false" ? .bool(false) : .string(raw)
        }
    }

    enum Failure: Error, Equatable {
        /// The server is not written as its own `[mcp_servers.NAME]` table.
        case notATable
        /// Its tables are split by another table.
        case split
        /// The rewrite did not read back as intended.
        case unverified
    }

    /// Where server `name`'s tables sit in `lines`: its own table and the
    /// subtables that follow it, up to (not including) the blank and
    /// comment lines before whatever comes next.
    struct Located {
        var lines: [String]
        var tables: [Header]
        var own: Int
        var last: Int
        var start: Int
        var end: Int
    }

    static func locate(_ text: String, name: String) -> Result<Located, Failure> {
        let lines = splitLines(text)
        let tables = tableHeaders(lines)
        guard let own = tables.firstIndex(where: { $0.path == ["mcp_servers", name] }) else { return .failure(.notATable) }
        var last = own
        while last + 1 < tables.count, tables[last + 1].path.starts(with: ["mcp_servers", name]) { last += 1 }
        if tables[(last + 1)...].contains(where: { $0.path.starts(with: ["mcp_servers", name]) }) { return .failure(.split) }
        let start = tables[own].line
        var end = last + 1 < tables.count ? tables[last + 1].line : lines.count
        while end > start + 1, isBlankOrComment(lines[end - 1]) { end -= 1 }
        return .success(Located(lines: lines, tables: tables, own: own, last: last, start: start, end: end))
    }

    static func newline(_ lines: [String]) -> String {
        lines.first { $0.hasSuffix("\r\n") } != nil ? "\r\n" : "\n"
    }

    /// `text` with server `name`'s tables replaced by one comment line, for
    /// rv's one entry: the line says where it went and keeps its place for undo.
    static func remove(_ text: String, name: String) -> Result<(text: String, block: Block), Failure> {
        let located: Located
        switch locate(text, name: name) {
        case .failure(let failure): return .failure(failure)
        case .success(let found): located = found
        }
        let lines = located.lines
        let marker = "# \(MCPDisplayedText.field(name)) runs through rv now (rv mcp remove puts it back)" + newline(lines)
        guard text.components(separatedBy: marker).count == 1 else { return .failure(.unverified) }
        let original = lines[located.start..<located.end].joined()
        let result = lines[..<located.start].joined() + marker + lines[located.end...].joined()
        return .success((result, Block(original: original, written: marker)))
    }

    /// `text` with `[mcp_servers.rv]` added at the end.
    static func appendOneEntry(_ text: String, rvPath: String) -> (text: String, block: Block) {
        let nl = newline(splitLines(text))
        var written = text.isEmpty || text.hasSuffix("\n") ? "" : nl
        if text.isEmpty == false { written += nl }
        written += "[mcp_servers.\(MCPHostSetup.oneEntryName)]" + nl
        written += "command = \(basic(rvPath))" + nl
        written += "args = [\(["mcp", "serve"].map(basic).joined(separator: ", "))]" + nl
        return (text + written, Block(original: "", written: written))
    }

    /// The one-entry file reads as the old one, without `removed`, plus rv's entry.
    static func verifyOneEntry(before: String, after: String, removed: Set<String>, rvPath: String) -> Bool {
        guard let old = try? MiniTOML.parse(before), let new = try? MiniTOML.parse(after) else { return false }
        var oldServers = old["mcp_servers"]?.tableValue ?? [:]
        var newServers = new["mcp_servers"]?.tableValue ?? [:]
        let one = MCPHostSetup.oneEntryName
        if let existing = oldServers[one] {
            guard existing == newServers[one] else { return false }
        } else {
            guard let entry = newServers[one]?.tableValue, entry["command"]?.stringValue == rvPath,
                entry["args"]?.stringArray == ["mcp", "serve"], entry.count == 2
            else { return false }
        }
        oldServers[one] = nil
        newServers[one] = nil
        for name in removed {
            guard oldServers[name] != nil, newServers[name] == nil else { return false }
            oldServers[name] = nil
        }
        guard oldServers == newServers else { return false }
        var restOld = old, restNew = new
        restOld["mcp_servers"] = nil
        restNew["mcp_servers"] = nil
        return restOld == restNew
    }

    /// `text` with server `name` launching `rv mcp serve --server server`.
    static func rewrite(
        _ text: String, name: String, server: String, rvPath: String
    ) -> Result<(text: String, block: Block), Failure> {
        let located: Located
        switch locate(text, name: name) {
        case .failure(let failure): return .failure(failure)
        case .success(let found): located = found
        }
        let (lines, tables, own, last, start) = (located.lines, located.tables, located.own, located.last, located.start)
        let blockEnd = located.end
        let block = Array(lines[start..<blockEnd])
        let newline = newline(lines)

        var kept: [String] = []
        var index = 0
        var dropping = false
        let headers = Dictionary(uniqueKeysWithValues: tables[own...last].map { ($0.line - start, $0.path) })
        while index < block.count {
            if let path = headers[index] {
                let wasDropping = dropping
                dropping = path.count >= 3 && launchSubtables.contains(path[2])
                // A dropped table takes the blank lines before it along.
                while dropping, kept.count > 3, kept.last?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
                    kept.removeLast()
                }
                if wasDropping, dropping == false, index > 0, kept.count > 3 { kept.append(newline) }
                if index == 0 {
                    kept.append(block[0].hasSuffix("\n") ? block[0] : block[0] + newline)
                    kept.append("command = \(basic(rvPath))" + newline)
                    kept.append("args = [\(["mcp", "serve", "--server", server].map(basic).joined(separator: ", "))]" + newline)
                } else if dropping == false {
                    kept.append(block[index])
                }
                index += 1
                continue
            }
            let span = valueSpan(block, from: index)
            let inOwnTable = headers.keys.filter { $0 <= index }.max() == 0
            if dropping == false, !(inOwnTable && keyName(block[index]).map(launchKeys.contains) == true) {
                kept += block[index..<span]
            }
            index = span
        }
        let written = kept.joined()
        let original = block.joined()
        let result = lines[..<start].joined() + written + lines[blockEnd...].joined()
        guard verify(before: text, after: result, name: name, server: server, rvPath: rvPath) else { return .failure(.unverified) }
        return .success((result, Block(original: original, written: written)))
    }

    /// `text` with `block.written` put back to `block.original`, or nil
    /// when the file no longer holds what rv wrote, exactly once.
    static func undo(_ text: String, block: Block) -> String? {
        let parts = text.components(separatedBy: block.written)
        guard parts.count == 2 else { return nil }
        return parts[0] + block.original + parts[1]
    }

    /// The rewritten file reads as the old one, except that `name` now
    /// launches rv (keeping what it did not launch with).
    static func verify(before: String, after: String, name: String, server: String, rvPath: String) -> Bool {
        guard let old = try? MiniTOML.parse(before), let new = try? MiniTOML.parse(after) else { return false }
        guard let oldServers = old["mcp_servers"]?.tableValue, let newServers = new["mcp_servers"]?.tableValue,
            let oldOwn = oldServers[name]?.tableValue, let newOwn = newServers[name]?.tableValue
        else { return false }
        guard newOwn["command"]?.stringValue == rvPath,
            newOwn["args"]?.stringArray == ["mcp", "serve", "--server", server]
        else { return false }
        for (key, value) in oldOwn where launchKeys.contains(key) == false {
            guard newOwn[key] == value else { return false }
        }
        guard Set(newOwn.keys).subtracting(["command", "args"]).isSubset(of: Set(oldOwn.keys)) else { return false }
        var otherOld = oldServers, otherNew = newServers
        otherOld[name] = nil
        otherNew[name] = nil
        guard otherOld == otherNew else { return false }
        var restOld = old, restNew = new
        restOld["mcp_servers"] = nil
        restNew["mcp_servers"] = nil
        return restOld == restNew
    }

    // MARK: - Text

    struct Header: Equatable {
        var line: Int
        var path: [String]
    }

    /// Lines with their endings kept, so joining them gives `text` back.
    static func splitLines(_ text: String) -> [String] {
        var lines: [String] = []
        var current = ""
        for character in text {
            current.append(character)
            if character == "\n" || character == "\r\n" {
                lines.append(current)
                current = ""
            }
        }
        if current.isEmpty == false { lines.append(current) }
        return lines
    }

    /// Every `[table]` header outside a multi-line value, with its key path.
    static func tableHeaders(_ lines: [String]) -> [Header] {
        var headers: [Header] = []
        var index = 0
        while index < lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("["), let path = headerPath(trimmed) {
                headers.append(Header(line: index, path: path))
                index += 1
            } else if trimmed.isEmpty || trimmed.hasPrefix("#") {
                index += 1
            } else {
                index = valueSpan(lines, from: index)
            }
        }
        return headers
    }

    /// `[a."b c".d]` → `["a", "b c", "d"]`; nil for `[[array]]` or bad text.
    static func headerPath(_ line: String) -> [String]? {
        guard line.hasPrefix("["), line.hasPrefix("[[") == false else { return nil }
        var path: [String] = []
        var scalars = Array(line.unicodeScalars.dropFirst())
        func skipSpaces() { while scalars.first == " " || scalars.first == "\t" { scalars.removeFirst() } }
        while true {
            skipSpaces()
            guard let first = scalars.first else { return nil }
            var key = ""
            if first == "\"" || first == "'" {
                scalars.removeFirst()
                while let next = scalars.first, next != first {
                    scalars.removeFirst()
                    if next == "\\", first == "\"" {
                        guard let escaped = scalars.first else { return nil }
                        scalars.removeFirst()
                        switch escaped {
                        case "\"": key.unicodeScalars.append("\"")
                        case "\\": key.unicodeScalars.append("\\")
                        default: return nil
                        }
                    } else {
                        key.unicodeScalars.append(next)
                    }
                }
                guard scalars.first == first else { return nil }
                scalars.removeFirst()
            } else {
                while let next = scalars.first, next.properties.isAlphabetic || ("0"..."9").contains(next) || next == "-" || next == "_" {
                    key.unicodeScalars.append(next)
                    scalars.removeFirst()
                }
                guard key.isEmpty == false else { return nil }
            }
            path.append(key)
            skipSpaces()
            guard let separator = scalars.first else { return nil }
            scalars.removeFirst()
            if separator == "." { continue }
            guard separator == "]" else { return nil }
            skipSpaces()
            guard scalars.isEmpty || scalars.first == "#" || scalars.allSatisfy({ $0 == "\r" || $0 == "\n" }) else { return nil }
            return path
        }
    }

    /// The bare or quoted first key of a `key = value` line.
    static func keyName(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let equals = trimmed.firstIndex(of: "=") else { return nil }
        var key = trimmed[..<equals].trimmingCharacters(in: .whitespaces)
        if let dot = key.firstIndex(of: "."), key.first != "\"", key.first != "'" { key = String(key[..<dot]) }
        if key.count >= 2, let first = key.first, first == "\"" || first == "'", key.last == first {
            key = String(key.dropFirst().dropLast())
        }
        return key.trimmingCharacters(in: .whitespaces)
    }

    /// The index after the last line of the value that starts at `from`:
    /// arrays, inline tables and triple-quoted strings may span lines.
    static func valueSpan(_ lines: [String], from: Int) -> Int {
        var depth = 0
        var triple: String?
        var index = from
        repeat {
            var scalars = Substring(lines[index])
            while let character = scalars.first {
                if let quote = triple {
                    if scalars.hasPrefix(quote) {
                        triple = nil
                        scalars = scalars.dropFirst(3)
                    } else {
                        scalars = scalars.dropFirst(character == "\\" && quote == "\"\"\"" ? 2 : 1)
                    }
                    continue
                }
                if scalars.hasPrefix("\"\"\"") || scalars.hasPrefix("'''") {
                    triple = String(scalars.prefix(3))
                    scalars = scalars.dropFirst(3)
                    continue
                }
                switch character {
                case "#": scalars = ""
                case "\"", "'":
                    scalars = scalars.dropFirst()
                    while let next = scalars.first, next != character {
                        scalars = scalars.dropFirst(next == "\\" && character == "\"" ? 2 : 1)
                    }
                    scalars = scalars.dropFirst()
                case "[", "{": depth += 1; scalars = scalars.dropFirst()
                case "]", "}": depth -= 1; scalars = scalars.dropFirst()
                default: scalars = scalars.dropFirst()
                }
            }
            index += 1
        } while index < lines.count && (depth > 0 || triple != nil)
        return index
    }

    static func isBlankOrComment(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.hasPrefix("#")
    }

    /// A TOML basic string.
    static func basic(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            case "\r": out += "\\r"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7f {
                    out += "\\u" + scalar.value.paddedDigits(width: 4, radix: 16, uppercase: true)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}
