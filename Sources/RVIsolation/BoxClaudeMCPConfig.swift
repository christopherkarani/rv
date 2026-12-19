import Foundation
import RVDomain

/// The `--mcp-config` Claude in the box starts with, fresh every launch.
/// The guest's `.claude.json` is Claude's own after its first launch (rv
/// seeds it once: it holds Claude's account state), so a server added on
/// the Mac later never reached the box. The Mac's servers, filtered as the
/// seed is (Mac-only ones left out, keys masked), travel on the command
/// line with the bridge's stand-ins, which win a shared name.
enum BoxClaudeMCPConfig {
    /// The JSON for `--mcp-config`; nil when there is no server to add.
    static func json(hostHome: String?, bridge: BoxMCPBridge.Endpoint?) -> String? {
        var servers = hostHome.map(macServers) ?? [:]
        if let bridge {
            for name in bridge.servers where BoxMCPBridge.isServerName(name) {
                servers[name] = .object([
                    "command": .string("python3"),
                    "args": .array(BoxMCPBridge.standInArguments(name, bridge).map(JSONValue.string)),
                ])
            }
        }
        guard servers.isEmpty == false else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(JSONValue.object(["mcpServers": .object(servers)])) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// `~/.claude.json`'s user servers as the box's seed would hold them.
    static func macServers(hostHome: String) -> [String: JSONValue] {
        guard let data = FileManager.default.contents(atPath: "\(hostHome)/.claude.json"),
            let (filtered, _) = BoxHomeStaging.apply(.claudeMCP, to: data),
            let decoded = try? JSONDecoder().decode(JSONValue.self, from: filtered),
            case .object(let servers)? = decoded["mcpServers"]
        else { return [:] }
        return servers.filter { BoxMCPBridge.isServerName($0.key) }
    }
}
