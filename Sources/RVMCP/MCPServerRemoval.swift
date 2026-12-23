import Foundation

/// What a server leaves behind in the apps when the person removes it from
/// rv: an entry that runs it alone through rv, and rv's note of the entry
/// the app had before, which an uninstall would put back.
public struct MCPServerRemoval: Sendable, Equatable {
    /// Apps whose settings had the server before rv took it over.
    public var had: [MCPHost] = []
    /// Entries for this one server, taken out of an app's settings.
    public var takenOut: [String] = []
    /// Files that still name it, because rv could not rewrite them.
    public var left: [String] = []

    public init() {}
}

extension MCPAdoption {
    /// The apps whose own list had `server` before rv took it over.
    public static func hadBefore(_ server: MCPServerDefinition, configDirectory: URL) -> [MCPHost] {
        let hosts = Set(MCPHostSetup.loadManifest(configDirectory).filter { isOriginal($0, of: server) }.map(\.host))
        return MCPHost.allCases.filter { hosts.contains($0.rawValue) }
    }

    /// The apps that start `server` themselves, around rv.
    public static func startsItself(_ server: MCPServerDefinition, entries: [MCPHostEntry]) -> [MCPHost] {
        let hosts = Set(entries.filter { entry in
            entry.governedServer == nil && entry.servesAll == false && entry.isDisabled == false && isSameServer(entry, server)
        }.map(\.host))
        return MCPHost.allCases.filter(hosts.contains)
    }

    /// Takes what `server` left in the apps' own settings: each file is
    /// backed up first, and one rv can't rewrite keeps its entry and its
    /// note. Call it once the server is out of mcp.json.
    public static func takeOut(
        _ server: MCPServerDefinition, files: [MCPHostFile], rvPath: String, configDirectory: URL,
        read: (URL) -> MCPInventory.HostFile = MCPInventory.readFile
    ) -> MCPServerRemoval {
        var removal = MCPServerRemoval()
        removal.had = hadBefore(server, configDirectory: configDirectory)
        for file in files where file.scope == .user {
            let contents = read(file.path)
            guard case .data(let data) = contents else { continue }
            guard case .success(let entries) = MCPInventory.entries(in: data, file: file) else {
                // Not readable as settings (a comment in it, say), so rv
                // can only tell whether the server is still named there.
                let text = String(decoding: data, as: UTF8.self)
                if text.contains("--server"), text.contains("\"\(server.name)\"") { removal.left.append(file.path.path) }
                continue
            }
            let names = Set(entries.filter { $0.governedServer == server.name && MCPHostSetup.isRVEntry($0, rvPath: rvPath) }.map(\.name))
            guard names.isEmpty == false else { continue }
            let snapshot = MCPHostSnapshot(
                file: file, state: MCPFileState(contents: contents, isSymbolicLink: MCPHostSetup.isSymbolicLink(file.path)))
            // No server is handed over and no rv entry is added: only
            // `names` go.
            let planned = MCPHostSetup.plan(
                snapshots: [snapshot], manifest: [], configuration: MCPConfiguration(), servers: [], rvPath: rvPath,
                oneEntry: [], retired: names)
            guard case .success(let plan) = planned,
                case .success(let result) = MCPHostSetup.apply(
                    plan, write: MCPHostSetup.diskWriter(configDirectory), saveManifest: { _ in true })
            else {
                removal.left.append(file.path.path)
                continue
            }
            removal.takenOut += result.changed
        }
        // An uninstall gives every app its own list back, without this one.
        let paths = Set(files.filter { $0.scope == .user }.map(\.path.path)).subtracting(removal.left)
        let records = MCPHostSetup.loadManifest(configDirectory)
        let kept = records.filter { (paths.contains($0.configPath) && isOriginal($0, of: server)) == false }
        if kept.count != records.count { _ = MCPHostSetup.saveManifest(kept, configDirectory) }
        return removal
    }

    /// Whether `record` keeps an app's own entry for `server`: the entry rv
    /// pointed at it, or one that runs the same thing.
    private static func isOriginal(_ record: MCPSetupRecord, of server: MCPServerDefinition) -> Bool {
        let codex = record.keyPath == MCPCodexRewrite.recordKeyPath
        func entry(_ value: JSONValue) -> MCPHostEntry? {
            let file = MCPHostFile(
                host: MCPHost(rawValue: record.host) ?? .cursor, scope: .user, path: URL(fileURLWithPath: record.configPath),
                format: .json(keyPath: record.keyPath, lenient: true, opencode: false))
            guard let object = (codex ? value["entry"] ?? .null : value).objectValue else { return nil }
            return record.host == MCPHost.opencode.rawValue
                ? MCPInventory.opencodeEntry(name: record.name, object: object, file: file)
                : MCPInventory.standardEntry(name: record.name, object: object, file: file)
        }
        guard let original = entry(record.original), original.servesAll == false else { return false }
        if entry(record.written)?.governedServer == server.name || original.governedServer == server.name { return true }
        return isSameServer(original, server)
    }
}
