import RVDomain
import Testing

@Suite("MCP servers that control the Mac")
struct MCPMacControlTests {
    @Test("told from the server's name, program and arguments", arguments: [
        (["open-computer-use", "open-computer-use", "mcp"], true, false),
        (["pw", "npx", "-y", "@playwright/mcp@latest"], false, true),
        (["dev", "npx", "chrome-devtools-mcp"], false, true),
        (["wax", "/Users/me/.local/bin/wax-mcp"], false, false),
        (["fetch", "npx", "fetch-mcp"], false, false),
    ] as [([String], Bool, Bool)])
    func words(entry: [String], screen: Bool, browser: Bool) {
        #expect(MCPMacControl.drivesScreen(entry) == screen)
        #expect(MCPMacControl.drivesBrowser(entry) == browser)
        #expect(MCPMacControl.drivesMac(entry) == (screen || browser))
    }
}
