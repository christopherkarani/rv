import Foundation

/// Mac-only MCP servers for Codex and Antigravity in the Linux box: the
/// same stand-ins Claude gets on its command line (``BoxMCPBridge``),
/// written into the agent's own MCP config instead, since neither CLI
/// takes one on the command line. Pure: laid over the staged box home.
///
/// - Codex: `~/.codex/config.toml` is rv's every launch (it carries the
///   model provider), so each stand-in is a `[mcp_servers."<name>"]` table
///   at its end.
/// - Antigravity CLI: `~/.gemini/config/mcp_config.json` (its global MCP
///   file) is rv's every launch too, the Mac's servers (Mac-only ones
///   dropped, keys masked) plus the stand-ins. A server added inside the
///   box with `agy mcp add` lasts for that launch only.
///
/// - Pi: `~/.pi/agent/mcp.json` (its user-level MCP file, `mcpServers` as
///   in `.mcp.json`) is rv's every launch, like Antigravity's. rv's
///   package also gets the stand-ins in `rv-context.json`; a mcp.json
///   entry of the same name wins over one the package registers.
///
/// The stand-ins name a port and token that change with the host process,
/// so they are never left as a copied file the box keeps.
package enum BoxMCPStandIns {
    /// Antigravity CLI's global MCP config, home-relative.
    package static let agyConfigPath = ".gemini/config/mcp_config.json"

    /// The files to lay over `home` for `agent`. Claude: none (its
    /// stand-ins travel on the command line).
    static func files(_ agent: BoxAgentLogin, over home: BoxHomeStagingPlan, bridge: BoxMCPBridge.Endpoint?)
        -> [BoxHomeFile]
    {
        let servers = bridge.map { endpoint in endpoint.servers.filter(BoxMCPBridge.isServerName) } ?? []
        switch agent {
        case .claude:
            return BoxClaudeMCPConfig.file(over: home, bridge: bridge).map { [$0] } ?? []
        case .opencode:
            // OpenCode's stand-ins go through rv's plugin (``BoxOpenCodeHome``).
            return []
        case .codex:
            guard let bridge, servers.isEmpty == false else { return [] }
            let text = home.file(CodexConfigFile.path).map { String(decoding: $0.contents, as: UTF8.self) } ?? ""
            let kept = CodexMCPTables.dropping(Set(servers), from: text)
            var body = kept
            while body.hasSuffix("\n\n") { body.removeLast() }
            if body.isEmpty == false, body.hasSuffix("\n") == false { body += "\n" }
            if body.isEmpty == false { body += "\n" }
            body += CodexMCPTables.standIns(servers, endpoint: bridge)
            return [BoxHomeFile(path: CodexConfigFile.path, contents: Data(body.utf8))]
        case .agy:
            var object = home.file(agyConfigPath)
                .flatMap { (try? JSONSerialization.jsonObject(with: $0.contents)) as? [String: Any] } ?? [:]
            var entries = object["mcpServers"] as? [String: Any] ?? [:]
            if let bridge {
                for name in servers { entries[name] = BoxMCPBridge.standIn(name, bridge) }
            }
            object["mcpServers"] = entries
            return BoxHomeStaging.json(object).map { [BoxHomeFile(path: agyConfigPath, contents: $0)] } ?? []
        case .pi:
            var object = home.file(BoxPiHome.mcpPath)
                .flatMap { (try? JSONSerialization.jsonObject(with: $0.contents)) as? [String: Any] } ?? [:]
            var entries = object["mcpServers"] as? [String: Any] ?? [:]
            if let bridge {
                // Pi's server names: letters, digits, `_` and `-` only.
                for name in servers where name.contains(".") == false { entries[name] = BoxMCPBridge.standIn(name, bridge) }
            }
            object["mcpServers"] = entries
            return BoxHomeStaging.json(object).map { [BoxHomeFile(path: BoxPiHome.mcpPath, contents: $0)] } ?? []
        }
    }
}

/// `[mcp_servers.<name>]` tables in Codex's `config.toml`, read and written
/// line by line (the same way rv lays its model provider over the file).
/// Inline forms (`[mcp_servers]` with `name = { … }`) are not read: a
/// Mac-only server written that way stays out of the bridge and fails to
/// start in the box, as it did before.
enum CodexMCPTables {
    /// The server a table header names, and whether it is the server's own
    /// table (`[mcp_servers.wax]`) rather than a sub-table
    /// (`[mcp_servers.wax.env]`). Nil for any other header.
    static func server(header line: String) -> (name: String, main: Bool)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("["), trimmed.hasPrefix("[[") == false, let close = trimmed.lastIndex(of: "]") else {
            return nil
        }
        let inner = trimmed[trimmed.index(after: trimmed.startIndex)..<close].trimmingCharacters(in: .whitespaces)
        let prefix = "mcp_servers."
        guard inner.hasPrefix(prefix) else { return nil }
        let rest = Substring(inner.dropFirst(prefix.count))
        let name: String
        let after: Substring
        if let quote = rest.first, quote == "\"" || quote == "'" {
            let body = rest.dropFirst()
            guard let end = body.firstIndex(of: quote) else { return nil }
            name = String(body[..<end])
            after = body[body.index(after: end)...]
        } else {
            let end = rest.firstIndex(of: ".") ?? rest.endIndex
            name = rest[..<end].trimmingCharacters(in: .whitespaces)
            after = rest[end...]
        }
        guard name.isEmpty == false else { return nil }
        let tail = after.trimmingCharacters(in: .whitespaces)
        guard tail.isEmpty || tail.hasPrefix(".") else { return nil }
        return (name, tail.isEmpty)
    }

    /// Servers only the Mac can reach: a stdio server ``BoxMCPReach`` says
    /// cannot start in the box, or a `url` on the Mac's loopback.
    static func macOnly(_ text: String) -> Set<String> {
        Set(shapes(joiningValues(text)).compactMap { name, shape in
            if let command = shape.command {
                return BoxMCPReach.macOnly(command: command, arguments: shape.arguments) ? name : nil
            }
            return shape.url.map(MacOnlyCommand.loopbackURL) == true ? name : nil
        })
    }

    /// `text` without the tables (and sub-tables) of `names`.
    static func dropping(_ names: Set<String>, from text: String) -> String {
        guard names.isEmpty == false else { return text }
        var kept: [String] = []
        var skipping = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") { skipping = server(header: trimmed).map { names.contains($0.name) } ?? false }
            if skipping == false { kept.append(line) }
        }
        return kept.joined(separator: "\n")
    }

    /// One `[mcp_servers."<name>"]` table per stand-in.
    static func standIns(_ names: [String], endpoint: BoxMCPBridge.Endpoint) -> String {
        names.map { name in
            let arguments = BoxMCPBridge.standInArguments(name, endpoint).map(basicString).joined(separator: ", ")
            return "# Set by rv for this box: \(name) runs on your computer, reached through rv's MCP gateway.\n"
                + "[mcp_servers.\(basicString(name))]\n"
                + "command = \"python3\"\n"
                + "args = [\(arguments)]\n"
        }.joined(separator: "\n")
    }

    /// A TOML basic string: quotes, backslashes and control characters escaped.
    static func basicString(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            case "\r": out += "\\r"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    out += String(format: "\\u%04X", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    /// A one-line TOML string value, quotes removed; nil for anything else.
    static func unquoted(_ raw: Substring) -> String? {
        var value = raw.trimmingCharacters(in: .whitespaces)
        if let hash = value.range(of: " #") { value = String(value[..<hash.lowerBound]).trimmingCharacters(in: .whitespaces) }
        guard value.count >= 2, let quote = value.first, quote == "\"" || quote == "'", value.last == quote else {
            return nil
        }
        return String(value.dropFirst().dropLast())
    }
}

extension CodexConfigFile {
    /// `text` with `[notice] hide_full_access_warning = true`: the box starts
    /// Codex with approvals and its own sandbox off (rv's box is the wall),
    /// and the one-time warning about that would only stand in the way. A
    /// `[notice]` table the user has keeps its other keys.
    /// `text` with Codex's own update check off (a top-level key, so it goes
    /// first). In the box Codex offered "Update now", whose `npm install`
    /// fails there (no write to the image's packages) and Codex then quit;
    /// the image pins Codex, and rv updates it with the image.
    static func withoutUpdateCheck(_ text: String) -> String {
        let key = "check_for_update_on_startup"
        var lines: [String] = []
        var topLevel = true
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") { topLevel = false }
            if topLevel, tomlKey(trimmed) == key { continue }
            lines.append(line)
        }
        let rest = lines.joined(separator: "\n")
        return "\(key) = false\n" + (rest.isEmpty ? "" : rest)
    }

    static func acknowledgingFullAccess(_ text: String) -> String {
        let key = "hide_full_access_warning"
        var lines: [String] = []
        var table: String?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") { table = trimmed }
            if table == "[notice]", tomlKey(trimmed) == key { continue }
            lines.append(line)
        }
        if let header = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "[notice]" }) {
            lines.insert("\(key) = true", at: header + 1)
            return lines.joined(separator: "\n")
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        let body = lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n\n"
        return body + "[notice]\n\(key) = true\n"
    }
}
