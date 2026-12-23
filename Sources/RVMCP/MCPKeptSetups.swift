import Foundation
import RVFileStore

/// `~/.config/rv/mcp-kept.json` (0600): the setups of servers the person
/// removed, or could not sign in to, so `rv mcp add resend` brings one back
/// without copying it again. Definitions only, in mcp.json's own shape: a
/// key is named, never held, and no sign-in is here. Nothing in it runs
/// until the person adds it again with Touch ID, reading what it will run.
public struct MCPKeptSetups: Sendable {
    public static let fileName = "mcp-kept.json"
    /// The newest this many; the oldest makes room.
    static let maximum = 32

    public var configDirectory: URL

    public init(configDirectory: URL) {
        self.configDirectory = configDirectory
    }

    private var fileURL: URL { configDirectory.appendingPathComponent(Self.fileName, isDirectory: false) }

    /// Empty when the file is missing or unusable.
    public func load() -> [MCPServerDefinition] {
        guard case .success(let data?) = OwnerOnlyFile.read(fileURL, maximumBytes: MCPConfiguration.maximumBytes),
            case .success(let configuration) = MCPConfiguration.decode(data)
        else { return [] }
        return configuration.servers
    }

    public func find(_ name: String) -> MCPServerDefinition? {
        load().last { $0.name.lowercased() == name.lowercased() }
    }

    @discardableResult
    public func keep(_ server: MCPServerDefinition) -> Bool {
        change { servers in
            servers.removeAll { $0.name.lowercased() == server.name.lowercased() }
            servers.append(server)
            servers.removeFirst(max(0, servers.count - Self.maximum))
        }
    }

    /// It is in mcp.json again, or the person has something else by that name.
    @discardableResult
    public func drop(_ name: String) -> Bool {
        change { $0.removeAll { $0.name.lowercased() == name.lowercased() } }
    }

    private func change(_ body: (inout [MCPServerDefinition]) -> Void) -> Bool {
        MCPFileLock.hold(configDirectory: configDirectory, name: ".mcp-kept.lock", timeout: 2) {
            let before = load()
            var after = before
            body(&after)
            guard after != before else { return true }
            let text = MCPConfiguration(servers: after).encoded().compactText
            return OwnerOnlyFile.write(Data((text + "\n").utf8), to: fileURL)
        } ?? false
    }
}
