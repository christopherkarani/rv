import Foundation

/// Whether a user's stdio MCP server can start inside the Linux box, or
/// only on this computer: a Mac, or a Linux machine (``HostOnlyPlaces``).
/// A server that can only start there is left out of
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

    /// True when the command runs a program of this computer, an argument
    /// names a file in a place only it has, the server drives a
    /// browser, or the command is a bare name the image does not have
    /// (`uvx`, `open-computer-use`).
    package static func macOnly(command: String, arguments: [String], places: HostOnlyPlaces = .here) -> Bool {
        places.matches(command) || arguments.contains { places.names($0) || drivesABrowser($0) }
            || places.isMissingInImage(command)
    }

    /// `@playwright/mcp@latest`, `chrome-devtools-mcp@0.9`: a browser server's package.
    static func drivesABrowser(_ argument: String) -> Bool {
        let lower = argument.lowercased()
        return browserPackages.contains { lower == $0 || lower.hasPrefix($0 + "@") }
    }
}
