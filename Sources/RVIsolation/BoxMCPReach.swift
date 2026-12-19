import Foundation

/// Whether a user's stdio MCP server can start inside the Linux box, or
/// only on the Mac. A server that can only start on the Mac is left out of
/// the box's copy of the agent's config, and reaches the box through rv's
/// bridge (``BoxMCPBridge``) when rv's gateway serves it. Before this,
/// `node /Users/me/AgentifyDesktop/mcp-server.mjs` and a bare
/// `open-computer-use` went into the box as they were and failed there
/// ("Cannot find module", "No such file or directory").
package enum BoxMCPReach {
    /// Programs the agent image has (`Packages/rv-microvm/image/Containerfile`)
    /// that MCP servers start with. Any other bare program name is one the
    /// box does not have.
    static let imagePrograms: Set<String> = [
        "node", "npx", "npm", "python3", "python", "pip", "pip3", "bash", "sh", "env", "git", "gh", "curl",
    ]

    /// True when the command runs a Mac program (``MacOnlyCommand``), an
    /// argument names a file in a Mac-only place, or the command is a bare
    /// name the image does not have (`uvx`, `open-computer-use`).
    package static func macOnly(command: String, arguments: [String]) -> Bool {
        if MacOnlyCommand.matches(command) { return true }
        if arguments.contains(where: namesMacPath) { return true }
        let program = command.trimmingCharacters(in: .whitespaces)
            .split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
        guard program.isEmpty == false, program.contains("/") == false else { return false }
        return imagePrograms.contains(program) == false
    }

    /// An argument that is, or carries after `=`, a path only the Mac has.
    static func namesMacPath(_ argument: String) -> Bool {
        let value = argument.split(separator: "=", maxSplits: 1).last.map(String.init) ?? argument
        return MacOnlyCommand.macPaths.contains { value.hasPrefix($0) } || value == "~"
    }
}
