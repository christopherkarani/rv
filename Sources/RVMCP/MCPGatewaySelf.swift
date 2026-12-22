import Foundation
import RVDomain

/// rv's own MCP gateway, met as an MCP server: a host config's `rv` entry
/// (`rv mcp serve`, which `rv mcp add` writes) read back as if it were one
/// more server. The gateway already serves every server in mcp.json, so as
/// a server of its own it would start itself, which starts itself again:
/// one more gateway and all its servers at every level. rv never picks it
/// up from a host config, never bridges it into a box, and never starts it.
public enum MCPGatewaySelf {
    /// True when `command args` is `rv mcp serve …`: by rv's program name,
    /// or by `rvExecutable` (the running rv, any name) when given.
    public static func starts(command: String, arguments: [String], rvExecutable: String? = nil) -> Bool {
        if RVOwnGatewayLaunch.matches(command: command, arguments: arguments) { return true }
        guard arguments.starts(with: ["mcp", "serve"]), let rvExecutable, command.hasPrefix("/") else { return false }
        return MCPFileIdentity.sameFile(command, rvExecutable)
    }

    /// The same for a host config's entry.
    public static func starts(_ entry: MCPHostEntry) -> Bool {
        guard case .stdio(let command, let arguments) = entry.transport else { return false }
        return starts(command: command, arguments: arguments)
    }

    /// The same for a server in mcp.json.
    public static func starts(_ definition: MCPServerDefinition) -> Bool {
        definition.remote == nil && starts(command: definition.command, arguments: definition.args)
    }
}

/// The words for a server that runs rv's own gateway.
enum MCPGatewaySelfWords {
    static let reason = "it runs rv's own MCP gateway, which already serves every server"

    static func fix(_ server: String) -> String {
        "rv mcp remove \(MCPDisplayedText.field(server))"
    }
}
