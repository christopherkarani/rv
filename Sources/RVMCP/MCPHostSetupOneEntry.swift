import Foundation

/// `rv mcp add` by default: each app gets one entry, `rv`, that runs
/// `rv mcp serve` for every server in mcp.json. The app's own entries for
/// servers rv now runs, and any older one-server rv entries, are taken out
/// of the app's user config; undo puts each back. A server added to rv
/// later reaches every app without touching their configs again.
extension MCPHostSetup {
    /// The name of rv's one entry in an app's config.
    public static let oneEntryName = "rv"

    /// rv's one entry in a JSON config.
    static func oneEntry(rvPath: String, opencode: Bool) -> JSONValue {
        var entry = JSONObject()
        if opencode {
            entry["type"] = .string("local")
            entry["command"] = .array([rvPath, "mcp", "serve"].map(JSONValue.string))
            entry["enabled"] = .bool(true)
        } else {
            entry["command"] = .string(rvPath)
            entry["args"] = .array(["mcp", "serve"].map(JSONValue.string))
        }
        return .object(entry)
    }

    /// Whether `entry` is an rv gateway launch of `rvPath` (one server or all).
    static func isRVEntry(_ entry: MCPHostEntry, rvPath: String) -> Bool {
        guard case .stdio(let command, _) = entry.transport, command == rvPath || entry.launches(rvPath) else { return false }
        return entry.governedServer != nil || entry.servesAll
    }

    /// The one-entry rewrite of a user JSON config: `names` and older rv
    /// entries out, `rv` in. Nil when there is nothing to change; a failure
    /// when an entry named `rv` is some other server.
    static func oneEntryJSON(
        root: JSONValue, file: MCPHostFile, keyPath: [String], opencode: Bool, names: Set<String>,
        configuration: MCPConfiguration, rvPath: String, addEntry: Bool = true, retired: Set<String> = []
    ) -> Result<(root: JSONValue, records: [MCPSetupRecord], changed: [String])?, MCPSetupError> {
        let path = file.path.path
        var servers = value(at: keyPath, in: root)?.objectValue ?? JSONObject()
        var records: [MCPSetupRecord] = []
        var changed: [String] = []
        var hasOne = false
        for (name, value) in servers.entries {
            guard let object = value.objectValue,
                let entry = opencode
                    ? MCPInventory.opencodeEntry(name: name, object: object, file: file)
                    : MCPInventory.standardEntry(name: name, object: object, file: file)
            else { continue }
            if entry.servesAll, isRVEntry(entry, rvPath: rvPath) {
                hasOne = true
                continue
            }
            if name == oneEntryName, addEntry { return .failure(.taken(path)) }
            // Taken out: servers rv now runs, and one-server rv entries for
            // a server mcp.json has (a dangling one is left for the person).
            let routed = names.contains(name) && entry.governedServer == nil
            let older = entry.governedServer.map { configuration.server(named: $0) != nil || retired.contains(name) } == true && isRVEntry(entry, rvPath: rvPath)
            guard routed || older else { continue }
            servers[name] = nil
            records.append(MCPSetupRecord(
                host: file.host.rawValue, configPath: path, keyPath: keyPath, name: name, original: value, written: .null))
            changed.append("\(MCPDisplayedText.field(name)) (\(file.host.rawValue), \(MCPDisplayedText.field(path)))")
        }
        if hasOne == false, addEntry {
            let entry = oneEntry(rvPath: rvPath, opencode: opencode)
            servers[oneEntryName] = entry
            records.append(MCPSetupRecord(
                host: file.host.rawValue, configPath: path, keyPath: keyPath, name: oneEntryName, original: .null, written: entry))
            changed.append("\(oneEntryName) (\(file.host.rawValue), \(MCPDisplayedText.field(path)))")
        }
        guard records.isEmpty == false else { return .success(nil) }
        let updated: JSONValue?
        if value(at: keyPath, in: root) == nil, keyPath.count == 1, var object = root.objectValue {
            object[keyPath[0]] = .object(servers)
            updated = .object(object)
        } else {
            updated = replacing(keyPath, in: root, with: .object(servers))
        }
        guard let updated else { return .failure(.writeFailed(path)) }
        return .success((updated, records, changed))
    }

    /// The one-entry rewrite of Codex's config.toml, as text: each server
    /// rv now runs becomes one comment line where its tables were, and
    /// `[mcp_servers.rv]` is added at the end.
    static func oneEntryCodex(
        text: String, file: MCPHostFile, entries: [MCPHostEntry], tables: [String: TOMLValue], names: Set<String>,
        configuration: MCPConfiguration, rvPath: String, addEntry: Bool = true, retired: Set<String> = []
    ) -> Result<(text: String, records: [MCPSetupRecord], changed: [String])?, MCPSetupError> {
        let path = file.path.path
        let before = text
        var text = text
        var records: [MCPSetupRecord] = []
        var changed: [String] = []
        var hasOne = false
        for entry in entries {
            if entry.servesAll, isRVEntry(entry, rvPath: rvPath) {
                hasOne = true
                continue
            }
            if entry.name == oneEntryName, addEntry { return .failure(.taken(path)) }
            let routed = names.contains(entry.name) && entry.governedServer == nil
            let older = entry.governedServer.map { configuration.server(named: $0) != nil || retired.contains(entry.name) } == true && isRVEntry(entry, rvPath: rvPath)
            guard routed || older else { continue }
            // Not its own table: left as it is (it still runs on its own).
            guard case .success(let removed) = MCPCodexRewrite.remove(text, name: entry.name) else { continue }
            text = removed.text
            records.append(MCPSetupRecord(
                host: file.host.rawValue, configPath: path, keyPath: MCPCodexRewrite.recordKeyPath, name: entry.name,
                original: .object([
                    "text": .string(removed.block.original),
                    "entry": tables[entry.name].map(MCPCodexRewrite.json) ?? .object(JSONObject()),
                ]),
                written: .object(["text": .string(removed.block.written), "entry": .null])))
            changed.append("\(MCPDisplayedText.field(entry.name)) (\(file.host.rawValue), \(MCPDisplayedText.field(path)))")
        }
        if hasOne == false, addEntry {
            let added = MCPCodexRewrite.appendOneEntry(text, rvPath: rvPath)
            text = added.text
            records.append(MCPSetupRecord(
                host: file.host.rawValue, configPath: path, keyPath: MCPCodexRewrite.recordKeyPath, name: oneEntryName,
                original: .object(["text": .string(""), "entry": .null]),
                written: .object([
                    "text": .string(added.block.written),
                    "entry": .object([
                        "command": .string(rvPath), "args": .array(["mcp", "serve"].map(JSONValue.string)),
                    ]),
                ])))
            changed.append("\(oneEntryName) (\(file.host.rawValue), \(MCPDisplayedText.field(path)))")
        }
        guard records.isEmpty == false else { return .success(nil) }
        guard MCPCodexRewrite.verifyOneEntry(
            before: before, after: text, removed: Set(records.map(\.name)).subtracting([oneEntryName]), rvPath: rvPath)
        else { return .failure(.writeFailed(path)) }
        return .success((text, records, changed))
    }
}
