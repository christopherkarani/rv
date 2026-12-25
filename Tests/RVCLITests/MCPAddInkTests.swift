#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import RVMCP
import RVTheme
import Testing
@testable import RVCLI

/// `rv mcp add` in rv ink, line by line against the approved mockup.
struct MCPAddInkTests {
    static let dark = Palette(for: ColorCapability(colorsEnabled: true))
    static let ink = Ink(dark)

    static let summary = """
        ◆ rv found 28 MCP servers in 9 apps  [0.4s]
          17  come in now      Codex 10 · Windsurf 4
           9  apps get rv      Claude Code · Cursor · +7 more
           4  need one answer  wax ×2 · context7
           4  plugin servers   a plugin's servers can't be routed yet
           1  stay out         node_repl · two keys in one value
          ◆ Touch ID to bring 17 servers under rv   details: rv mcp add --details
        ◐ wax in Claude Desktop isn't the wax rv runs
            rv's wax   rv mcp serve wax
            theirs     npx wax-server
        ✓ 21 more servers go through rv. 23 of 28 now.  [6.2s]
        """

    @Test func colourOffIsTheSameWords() {
        #expect(MCPAddInk.paint(Self.summary, palette: colorOffPalette) == Self.summary)
    }

    @Test func everyLineFollowsRvInk() {
        let lines = MCPAddInk.paint(Self.summary, palette: Self.dark).split(separator: "\n").map(String.init)
        let ink = Self.ink
        #expect(lines[0] == ink.name("◆ rv found 28 MCP servers in 9 apps") + "  " + ink.detail("[0.4s]"))
        #expect(lines[1] == "  " + ink.name("17") + "  come in now      " + ink.detail("Codex 10 · Windsurf 4"))
        #expect(lines[3] == "   " + ink.warn("4") + "  need one answer  " + ink.detail("wax ×2 · context7"))
        #expect(lines[5] == "   " + ink.bad("1") + "  stay out         " + ink.detail("node_repl · two keys in one value"))
        #expect(lines[6].contains(ink.command("rv mcp add --details")))
        #expect(lines[6].hasPrefix("  " + ink.name("◆") + " Touch ID"))
        #expect(lines[8] == "    " + ink.detail("rv's wax") + "   rv mcp serve wax")
        #expect(lines[9] == "    " + ink.detail("theirs") + "     npx wax-server")
        #expect(lines[10].hasSuffix(ink.detail("[6.2s]")))
        #expect(lines[10].hasPrefix(ink.done + " 21 more"))
    }

    @Test func manyAppsNeverWrap() {
        let hosts = Array(MCPHost.allCases.prefix(5))
        #expect(MCPAdoptText.appList(hosts).hasSuffix("· +3 more"))
    }

    /// Ctrl-C is a key at the questions, so it cancels like esc and the
    /// terminal is put back.
    @Test func rawModeReadsCtrlCAsAKey() {
        var terminal = termios()
        terminal.c_lflag = tcflag_t(ICANON | ECHO | ISIG | IEXTEN)
        #expect(MCPTerminalPicker.rawMode(terminal).c_lflag == tcflag_t(IEXTEN))
    }
}
