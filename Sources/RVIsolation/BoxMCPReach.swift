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

    /// Servers that drive a browser, which the image does not have: they
    /// start in the box but cannot open a page, so they run on the Mac
    /// (Chris, 19 Dec 2026: every Mac-side server reaches boxes, desktop
    /// and browser control too).
    static let browserPackages = ["@playwright/mcp", "chrome-devtools-mcp", "@browsermcp/mcp", "puppeteer-mcp"]

    /// True when the command runs a Mac program (``MacOnlyCommand``), an
    /// argument names a file in a Mac-only place, the server drives a
    /// browser, or the command is a bare name the image does not have
    /// (`uvx`, `open-computer-use`).
    package static func macOnly(command: String, arguments: [String]) -> Bool {
        if MacOnlyCommand.matches(command) { return true }
        if arguments.contains(where: namesMacPath) || arguments.contains(where: drivesABrowser) { return true }
        let program = command.trimmingCharacters(in: .whitespaces)
            .split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
        guard program.isEmpty == false, program.contains("/") == false else { return false }
        return imagePrograms.contains(program) == false
    }

    /// `@playwright/mcp@latest`, `chrome-devtools-mcp@0.9`: a browser server's package.
    static func drivesABrowser(_ argument: String) -> Bool {
        let lower = argument.lowercased()
        return browserPackages.contains { lower == $0 || lower.hasPrefix($0 + "@") }
    }

    /// An argument that is, or carries after `=`, a path only the Mac has.
    static func namesMacPath(_ argument: String) -> Bool {
        let value = argument.split(separator: "=", maxSplits: 1).last.map(String.init) ?? argument
        return MacOnlyCommand.macPaths.contains { value.hasPrefix($0) } || value == "~"
    }
}
