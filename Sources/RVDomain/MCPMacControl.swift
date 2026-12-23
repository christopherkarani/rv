/// MCP servers that click and type on the Mac itself: its screen, or a
/// browser on it. Told from the words of the server's entry (its name,
/// program and arguments). Shared by the page that names what a server
/// reaches and by the box, where these are off until the person turns one
/// on for that box (Chris, 23 Dec 2026).
public enum MCPMacControl {
    private static let browsers = ["playwright", "puppeteer", "chrome-devtools", "browser-use", "browsermcp", "selenium"]
    private static let screens = ["computer-use", "agentify-desktop", "desktop-commander", "screen-use", "macos-automator"]

    /// Clicks and types anywhere on the screen.
    public static func drivesScreen(_ words: [String]) -> Bool { names(screens, in: words) }

    /// Clicks and types in a browser.
    public static func drivesBrowser(_ words: [String]) -> Bool { names(browsers, in: words) }

    /// Either: off in a box until the person turns it on there.
    public static func drivesMac(_ words: [String]) -> Bool { drivesScreen(words) || drivesBrowser(words) }

    private static func names(_ parts: [String], in words: [String]) -> Bool {
        words.contains { word in
            let lower = word.lowercased()
            return parts.contains { lower.contains($0) }
        }
    }
}
