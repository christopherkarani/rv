import Foundation
import enum RVDomain.PathText

/// What a server can touch beyond answering questions, in words a person
/// reads: which sites it calls, and whether it drives the browser or the
/// screen of this Mac. Told from the command and address in mcp.json.
public enum MCPReach: Sendable, Equatable {
    /// Clicks and types in a browser on this Mac.
    case browser
    /// Clicks and types anywhere on this Mac's screen.
    case screen
    /// Runs containers through Docker.
    case docker
    /// The provider's own server.
    case site(String)
    /// Runs sealed, and may call these sites.
    case sealed([String])
    /// Runs with nothing around it.
    case open

    private static let browsers = [
        "playwright", "puppeteer", "chrome-devtools", "browser-use", "browserbase", "browsermcp", "selenium",
    ]
    private static let screens = ["computer-use", "agentify-desktop", "desktop-commander", "screen-use", "macos-automator"]

    public static func of(_ server: MCPServerDefinition) -> MCPReach {
        if let remote = server.remote { return .site(remote.url.host ?? remote.url.absoluteString) }
        let words = ([server.name, server.command] + server.args).map { $0.lowercased() }
        func names(_ parts: [String]) -> Bool { words.contains { word in parts.contains(where: word.contains) } }
        if names(screens) { return .screen }
        if names(browsers) { return .browser }
        if PathText.lastComponent(server.command) == "docker" { return .docker }
        guard let sandbox = server.sandbox else { return .open }
        return .sealed(sandbox.hosts)
    }

    /// The short warning beside its name wherever it is listed; nil when
    /// there is nothing to keep in sight.
    public var label: String? {
        switch self {
        case .browser: "drives browser"
        case .screen: "uses your screen"
        case .docker, .site, .sealed, .open: nil
        }
    }

    /// The `Reaches` line of the server's own page.
    public var sentence: String {
        switch self {
        case .browser: return "your Mac's browser, even from a box"
        case .screen: return "your Mac's screen and keyboard, even from a box"
        case .docker: return "Docker on your Mac"
        case .site(let host): return host
        case .open: return "anything you can, on your Mac"
        case .sealed(let hosts):
            guard hosts.isEmpty == false else { return "nothing outside its own sandbox" }
            let shown = hosts.prefix(3).joined(separator: ", ")
            return hosts.count > 3 ? "\(shown) and \(hosts.count - 3) more sites" : shown
        }
    }

    /// Whether the sentence is one to keep in sight.
    public var isWide: Bool {
        switch self {
        case .browser, .screen, .open: true
        case .docker, .site, .sealed: false
        }
    }
}
