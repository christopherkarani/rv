import Foundation
import RVDomain

/// The MCP config Claude in the box starts with (`--mcp-config <file>`),
/// fresh every launch. The guest's `.claude.json` is Claude's own after its
/// first launch (rv seeds it once: it holds Claude's account state), so a
/// server added on the Mac later never reached the box. The Mac's servers,
/// as the staged `.claude.json` holds them (Mac-only ones left out, keys
/// masked, the secret scan passed), and the bridge's stand-ins, which win
/// a shared name, go in a staged rv-owned file: on the command line they
/// were in the Mac's process list, token and all.
enum BoxClaudeMCPConfig {
    /// The file in the box home.
    static let path = ".rv/claude-mcp.json"

    /// Where Claude reads it in the guest: in this launch's stage, which
    /// the VM sees read-only and rv keeps until the run ends. Not the copy
    /// in the home: an agent that joins a running box gets a home of its
    /// own (`.rv-seats/<seat>`), which the Mac does not know when it builds
    /// the command. Nil for a token that is not one.
    static func guestPath(token: String) -> String? {
        guard BoxHomeStage.isToken(token) else { return nil }
        return "\(BoxHomeStage.guestDirectory)/\(token)/\(BoxHomeStage.ownedFolder)/\(path)"
    }

    /// The staged file; always written for Claude, so `--mcp-config` never
    /// names a missing file (an empty server list when there is none).
    static func file(over home: BoxHomeStagingPlan, bridge: BoxMCPBridge.Endpoint?) -> BoxHomeFile? {
        var servers = home.file(".claude.json").map { macServers($0.contents) } ?? [:]
        if let bridge {
            for name in bridge.servers where BoxMCPBridge.isServerName(name) {
                servers[name] = .object([
                    "command": .string("python3"),
                    "args": .array(BoxMCPBridge.standInArguments(name, bridge).map(JSONValue.string)),
                ])
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(JSONValue.object(["mcpServers": .object(servers)])) else { return nil }
        return BoxHomeFile(path: path, contents: data)
    }

    /// The user servers of a staged (already filtered) `.claude.json`.
    static func macServers(_ staged: Data) -> [String: JSONValue] {
        guard let decoded = try? JSONDecoder().decode(JSONValue.self, from: staged),
            case .object(let servers)? = decoded["mcpServers"]
        else { return [:] }
        return servers.filter { BoxMCPBridge.isServerName($0.key) }
    }
}
