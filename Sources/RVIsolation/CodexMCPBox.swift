import Foundation

/// Codex's `[mcp_servers.<name>]` tables as the box needs them. Codex
/// starts a stdio server with only `HOME`, `LANG`, `PATH` and `TERM`, and
/// the box reaches the internet only through rv's proxy, so `npx` servers
/// (context7, sequential-thinking, playwright) could not fetch their
/// package and failed (`getaddrinfo EAI_AGAIN registry.npmjs.org`). Each
/// one is told to take the proxy variables (`env_vars`) and given time for
/// a first `npx` download (7 to 32 s on Chris's Mac, past Codex's 10 s).
extension CodexMCPTables {
    /// The proxy variables rv sets in the box, by name: their values carry
    /// the launch's proxy credential, which never goes into a file.
    static let proxyVariables = [
        "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "ALL_PROXY", "https_proxy", "http_proxy", "no_proxy", "all_proxy",
    ]
    static let startupSeconds = 60

    /// A server table's main keys, as far as the box cares.
    struct Shape: Equatable {
        var command: String?
        var arguments: [String] = []
        var url: String?
    }

    /// `text` with every value that goes on over several lines (an `args`
    /// array, an `env` inline table) joined onto its key's line, comments
    /// inside it dropped. The secret mask and the readers below see one
    /// line per key. A Windows line ending is one `Character` that is not
    /// "\n": every line comes out ending in "\n", so no reader after this
    /// one takes the whole file for a single line.
    static func joiningValues(_ text: String) -> String {
        var out: [String] = []
        var pending: String?
        let isLineEnd: (Character) -> Bool = { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: isLineEnd).map(String.init) {
            if let open = pending {
                let joined = open + " " + BoxHomeSecretMask.uncommented(line).trimmingCharacters(in: .whitespaces)
                if BoxHomeSecretMask.opensValue(joined) { pending = joined } else { out.append(joined); pending = nil }
                continue
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if CodexConfigFile.tomlKey(trimmed) != nil, BoxHomeSecretMask.opensValue(line) {
                pending = BoxHomeSecretMask.uncommented(line).trimmingCharacters(in: .whitespaces)
            } else {
                out.append(line)
            }
        }
        if let pending { out.append(pending) }
        return out.joined(separator: "\n")
    }

    /// Each server's main table, read from `text` after ``joiningValues``.
    static func shapes(_ text: String) -> [String: Shape] {
        var found: [String: Shape] = [:]
        var current: (name: String, main: Bool)?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") {
                current = server(header: trimmed)
                if let table = current, table.main, found[table.name] == nil { found[table.name] = Shape() }
                continue
            }
            guard let table = current, table.main, let key = CodexConfigFile.tomlKey(trimmed),
                let equals = trimmed.firstIndex(of: "=")
            else { continue }
            let value = String(trimmed[trimmed.index(after: equals)...])
            switch key {
            case "command": found[table.name]?.command = unquoted(Substring(value))
            case "args": found[table.name]?.arguments = BoxHomeSecretMask.stringArray(value) ?? []
            case "url": found[table.name]?.url = unquoted(Substring(value))
            default: break
            }
        }
        return found
    }

    /// `text` with `env_vars` (the proxy variables) and a first-start
    /// allowance added to each stdio server's table that sets neither.
    static func reachingTheBoxProxy(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var tables: [(header: Int, keys: Set<String>, stdio: Bool)] = []
        var inServer = false
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") {
                inServer = server(header: trimmed)?.main == true
                if inServer { tables.append((index, [], false)) }
                continue
            }
            guard inServer, let key = CodexConfigFile.tomlKey(trimmed) else { continue }
            tables[tables.count - 1].keys.insert(key)
            if key == "command" { tables[tables.count - 1].stdio = true }
        }
        var out = lines
        for table in tables.reversed() where table.stdio {
            var added: [String] = []
            if table.keys.contains("env_vars") == false {
                added.append("env_vars = [" + proxyVariables.map(basicString).joined(separator: ", ") + "]")
            }
            if table.keys.contains("startup_timeout_sec") == false {
                added.append("startup_timeout_sec = \(startupSeconds)")
            }
            out.insert(contentsOf: added, at: table.header + 1)
        }
        return out.joined(separator: "\n")
    }
}
