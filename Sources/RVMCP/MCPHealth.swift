import Foundation
import RVFileStore

/// How a server is, as the gateway running it last saw it.
public enum MCPServerHealth: String, Sendable, Equatable {
    case up
    /// Its provider refused the sign-in rv holds.
    case signedOut
    /// It would not start, or went away and stayed away.
    case down
    /// An app's entry asks rv for it and mcp.json has no such server.
    case missing
}

/// `~/.config/rv/mcp-health.json` (0600): the last thing a running gateway
/// or `rv mcp fix` saw of each server, so `rv mcp` can say "its sign-in
/// ran out" without starting anything. Names and states only.
public struct MCPHealthFile: Sendable {
    public static let fileName = "mcp-health.json"
    static let maximumBytes = 256 * 1024

    public var configDirectory: URL

    public init(configDirectory: URL) {
        self.configDirectory = configDirectory
    }

    private var fileURL: URL { configDirectory.appendingPathComponent(Self.fileName, isDirectory: false) }

    /// Empty when the file is missing or unusable: nothing is known.
    public func load() -> [String: MCPServerHealth] {
        guard case .success(let data?) = OwnerOnlyFile.read(fileURL, maximumBytes: Self.maximumBytes),
            let servers = (try? JSONValue.parse(data))?["servers"]?.objectValue
        else { return [:] }
        return Dictionary(uniqueKeysWithValues: servers.keys.compactMap { name in
            servers[name]?.stringValue.flatMap(MCPServerHealth.init(rawValue:)).map { (name, $0) }
        })
    }

    /// Keeps what was seen of these servers beside what is known of the
    /// others. Writes only when something changed.
    @discardableResult
    public func note(_ seen: [String: MCPServerHealth]) -> Bool {
        change { $0.merge(seen) { $1 } }
    }

    /// The person removed `server`.
    @discardableResult
    public func forget(_ server: String) -> Bool {
        change { $0[server] = nil }
    }

    /// Exactly `names` are missing now. Returns the ones that were not
    /// known to be, so each is told once; empty when it can't be written,
    /// or the same news would come every minute.
    public func missing(_ names: Set<String>) -> [String] {
        var new: [String] = []
        let written = change { servers in
            new = names.filter { servers[$0] != .missing }.sorted()
            servers = servers.filter { $0.value != .missing || names.contains($0.key) }
            for name in new { servers[name] = .missing }
        }
        return written ? new : []
    }

    private func change(_ body: (inout [String: MCPServerHealth]) -> Void) -> Bool {
        MCPFileLock.hold(configDirectory: configDirectory, name: ".mcp-health.lock", timeout: 1) {
            let before = load()
            var after = before
            body(&after)
            guard after != before else { return true }
            var servers = JSONObject()
            for (name, health) in after.sorted(by: { $0.key < $1.key }) { servers[name] = .string(health.rawValue) }
            let text = JSONValue.object(["version": .int(1), "servers": .object(servers)]).compactText
            return OwnerOnlyFile.write(Data((text + "\n").utf8), to: fileURL)
        } ?? false
    }
}
