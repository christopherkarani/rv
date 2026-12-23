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

    /// Servers that open a browser of their own. They run in the box and
    /// open its Chromium (``BoxBrowser``), never the Mac's (Chris, 23 Dec
    /// 2026, in place of 19 Dec's "browser control too").
    static let browserPackages = [
        "@playwright/mcp", "chrome-devtools-mcp", "puppeteer-mcp", "puppeteer-mcp-server", "@modelcontextprotocol/server-puppeteer",
    ]
    /// Drives the person's own Chrome through its extension, so it works
    /// only on the Mac.
    static let macBrowserPackages = ["@browsermcp/mcp"]

    /// True when the command runs a Mac program (``MacOnlyCommand``), an
    /// argument names a file in a Mac-only place, or the command is a bare
    /// name the image does not have (`uvx`, `open-computer-use`). A server
    /// that drives a browser counts too: its entry as written is for the
    /// Mac's browser, and ``inBoxBrowser(arguments:)`` writes the box's.
    package static func macOnly(command: String, arguments: [String]) -> Bool {
        if MacOnlyCommand.matches(command) { return true }
        if arguments.contains(where: namesMacPath) || arguments.contains(where: { isPackage($0, of: browserPackages + macBrowserPackages) }) { return true }
        let program = command.trimmingCharacters(in: .whitespaces)
            .split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
        guard program.isEmpty == false, program.contains("/") == false else { return false }
        return imagePrograms.contains(program) == false
    }

    /// `@playwright/mcp@latest`, `chrome-devtools-mcp@0.9`: one of `packages`.
    static func isPackage(_ argument: String, of packages: [String]) -> Bool {
        let lower = argument.lowercased()
        return packages.contains { lower == $0 || lower.hasPrefix($0 + "@") }
    }

    /// What starts a browser server in the box: `npx -y` and its package
    /// with the user's own words, less those about a browser on the Mac.
    /// Nil when the entry is not one of ``browserPackages``.
    package static func inBoxBrowser(arguments: [String]) -> [String]? {
        guard let start = arguments.firstIndex(where: { isPackage($0, of: browserPackages) }) else { return nil }
        let macBrowser: Set<String> = [
            "browser", "channel", "executable-path", "executablepath", "user-data-dir", "userdatadir", "cdp-endpoint",
            "browserurl", "browser-url", "wsendpoint", "ws-endpoint", "extension", "autoconnect", "auto-connect", "storage-state", "config",
        ]
        var kept = ["-y", arguments[start]]
        var rest = arguments[(start + 1)...]
        while let word = rest.popFirst() {
            let name = word.drop { $0 == "-" }.prefix { $0 != "=" }.lowercased()
            if word.hasPrefix("-"), macBrowser.contains(name) {
                // Its value goes too, unless it has none or carries it itself.
                if word.contains("=") == false, let next = rest.first, next.hasPrefix("-") == false { rest.removeFirst() }
                continue
            }
            if namesMacPath(word) { continue }
            kept.append(word)
        }
        return kept
    }

    /// An argument that is, or carries after `=`, a path only the Mac has.
    static func namesMacPath(_ argument: String) -> Bool {
        let value = argument.split(separator: "=", maxSplits: 1).last.map(String.init) ?? argument
        return MacOnlyCommand.macPaths.contains { value.hasPrefix($0) } || value == "~"
    }
}
