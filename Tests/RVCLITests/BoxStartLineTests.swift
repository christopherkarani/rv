import Foundation
import RVIsolation
import RVMCP
import RVTheme
import Testing
@testable import RVCLI
import RVTheme

@Suite("rv claude's one start line")
struct BoxStartLineTests {
    let plain = BoxInk.palette(isTerminal: false, environment: [:])

    @Test func oneLineNamesTheWallServersGhKeysAndTime() {
        let summary = BoxStartSummary(agent: "claude", servers: ["wax"], github: true, logins: 1)
        let line = BoxStartLine.text(
            summary, wall: .linux, keys: 2, seconds: 0.84, firstStart: false, next: nil, palette: plain)
        #expect(line == "◆ rv claude · boxed · micro-VM · wax, gh, 2 keys ready [0.8s]\n")
    }

    /// rv ink: `◆ rv claude` bold, the details and the time grey.
    @Test func inColourTheNameIsBoldAndTheDetailsGrey() {
        let colour = BoxInk.palette(isTerminal: true, environment: ["TERM": "xterm-256color"])
        let summary = BoxStartSummary(agent: "claude")
        let line = BoxStartLine.text(summary, wall: .linux, keys: 0, seconds: 0.8, firstStart: false, next: nil, palette: colour)
        #expect(line.hasPrefix(colour.fact + "◆ rv claude" + colour.reset))
        #expect(line.contains(colour.silver + " · boxed · micro-VM · ready" + colour.reset))
        #expect(line.contains(colour.silver + "[0.8s]" + colour.reset))
    }

    @Test func aBoxWithNothingWiredIsJustReady() {
        let summary = BoxStartSummary(agent: "agy")
        #expect(BoxStartLine.text(summary, wall: .cage, keys: 0, seconds: 1.24, firstStart: false, next: nil, palette: plain)
            == "◆ rv agy · boxed · Mac cage · ready [1.2s]\n")
        // Mac-only servers are only bridged into the micro-VM.
        let withServers = BoxStartSummary(agent: "codex", servers: ["wax"])
        #expect(BoxStartLine.text(withServers, wall: .cage, keys: 1, seconds: 1.5, firstStart: false, next: nil, palette: plain)
            == "◆ rv codex · boxed · Mac cage · 1 key ready [1.5s]\n")
    }

    /// A project's first start shows what rv did as ✓ steps: only the
    /// steps that happened, the real total on the Box line.
    @Test func aFirstStartShowsItsSteps() {
        let summary = BoxStartSummary(
            agent: "claude", servers: ["wax", "linear"], github: true, logins: 1, folder: "~/code/app",
            loginNames: ["OPENAI_API_KEY"])
        let text = BoxStartLine.text(
            summary, wall: .linux, keys: 3, seconds: 0.62, firstStart: true, next: nil, palette: plain)
        #expect(text == """
            ◆ rv claude · ~/code/app
            ✓ Box       micro-VM [0.6s]
            ✓ Keys      OPENAI_API_KEY, 2 project keys as stand-ins
            ✓ MCP       wax, linear, gh through rv
              Ready. Ctrl-] d steps away · rv undo rewinds a turn
              rv undo can't take back pushes, API calls or uploads

            """)
    }

    /// Slower than two seconds, a later start shows its steps too; a step
    /// that didn't happen is left out, and so is the first-start note.
    @Test func aSlowStartShowsItsStepsWithoutTheFirstStartNote() {
        let summary = BoxStartSummary(agent: "codex", folder: "~/mono")
        let text = BoxStartLine.text(
            summary, wall: .cage, keys: 0, seconds: 14.2, firstStart: false, next: nil, palette: plain)
        #expect(text == """
            ◆ rv codex · ~/mono
            ✓ Box       Mac cage [14s]
              Ready. rv undo rewinds a turn

            """)
        #expect(BoxStartLine.showsSteps(firstStart: false, seconds: 2.0) == false)
        #expect(BoxStartLine.showsSteps(firstStart: false, seconds: 2.1))
    }

    @Test func onlyWhatNeedsYouFollowsTheLine() {
        let summary = BoxStartSummary(agent: "claude")
        let text = BoxStartLine.text(
            summary, wall: .linux, keys: 0, seconds: 1, firstStart: true, next: "rv auth claude login", palette: plain)
        #expect(text.split(separator: "\n").count == 5)
        #expect(text.contains("Ctrl-] d steps away"))
        // The first start says once what rv undo can't take back.
        #expect(text.contains("rv undo can't take back pushes, API calls or uploads"))
        #expect(BoxStartLine.text(summary, wall: .cage, keys: 1, seconds: 1, firstStart: false, next: nil, palette: plain)
            .contains("rv undo") == false)
        #expect(text.hasSuffix("> rv auth claude login\n"))
    }

    /// Started below the project, the line names the folder it boxed.
    @Test func theLineNamesTheBoxedFolderWhenItIsNotTheCwd() {
        let below = BoxAgentFrontDoor.startSummary(
            agent: "claude", wall: .linux, held: [], servers: [], keys: nil, started: ContinuousClock.now,
            project: "/Users/me/mono", directory: "/Users/me/mono/app", home: "/Users/me")
        #expect(BoxStartLine.text(below, wall: .linux, keys: 0, seconds: 0.5, firstStart: false, next: nil, palette: plain)
            == "◆ rv claude · ~/mono · boxed · micro-VM · ready [0.5s]\n")
        #expect(below.folder == "~/mono")
        let same = BoxAgentFrontDoor.startSummary(
            agent: "claude", wall: .linux, held: [], servers: [], keys: nil, started: ContinuousClock.now,
            project: "/Users/me/mono", directory: "/Users/me/mono", home: "/Users/me")
        #expect(same.place == nil)
    }

    @Test func theSummaryCountsLoginsApartFromGitHub() {
        let summary = BoxAgentFrontDoor.startSummary(
            agent: "codex", wall: .linux, held: ["OPENAI_API_KEY", "RV_GIT_GITHUB", "RV_GH_GITHUB"],
            servers: ["wax"], keys: nil, started: ContinuousClock.now)
        #expect(summary.github && summary.logins == 1 && summary.servers == ["wax"])
        #expect(summary.loginNames == ["OPENAI_API_KEY"])
        let caged = BoxAgentFrontDoor.startSummary(
            agent: "claude", wall: .cage, held: [], servers: ["wax"], keys: nil, started: ContinuousClock.now)
        #expect(caged.github == false && caged.logins == 0 && caged.servers.isEmpty)
    }

    @Test func theKeyCountIsTakenWhenReadyAndNeverHoldsTheLineLong() throws {
        #expect(BoxKeyCount.known(3).value(waitingMilliseconds: 0) == 3)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rv-start-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try "OPENAI_API_KEY=sk-live-0123456789abcdefghijklmnop\n".write(toFile: folder + "/.env", atomically: true, encoding: .utf8)
        #expect(BoxKeyCount.start(project: folder).value(waitingMilliseconds: 5000) == 1)
        #expect(BoxKeyCount.start(project: folder + "/missing").value(waitingMilliseconds: 5000) == nil)
    }

    @Test func codexAndAgyPickUpTheirOwnConfigsServers() throws {
        func entry(_ name: String, host: MCPHost, path: String) -> MCPHostEntry {
            MCPHostEntry(host: host, scope: .user, configPath: path, name: name, transport: .stdio(command: "/Users/me/bin/\(name)", args: []))
        }
        let entries = [
            entry("wax", host: .codex, path: "/Users/me/.codex/config.toml"),
            entry("cl", host: .claudeCode, path: "/Users/me/.claude.json"),
            entry("cli", host: .antigravity, path: "/Users/me/.gemini/config/mcp_config.json"),
            entry("app", host: .antigravity, path: "/Users/me/.gemini/antigravity/mcp_config.json"),
        ]
        #expect(BoxMCPPickup.candidates(entries: entries, configured: [], declined: [], source: try #require(.of(.codex))) == ["wax"])
        #expect(BoxMCPPickup.candidates(entries: entries, configured: [], declined: [], source: try #require(.of(.agy))) == ["cli"])
        #expect(BoxMCPPickup.candidates(entries: entries, configured: [], declined: []) == ["cl"])
        #expect(BoxMCPPickup.bridged(entries: entries, configured: ["cli"], source: try #require(.of(.agy))) == ["cli"])
        // Pi's pickup reads Pi's own mcp.json (BoxMCPPickup.piEntries), not Claude's.
        #expect(BoxMCPPickup.Source.of(.pi)?.name == "Pi")
        #expect(BoxMCPPickup.candidates(entries: entries, configured: [], declined: [], source: try #require(.of(.pi))).isEmpty)
    }

    // MARK: v2 (mockup 2mRemSYPnLNsKg8ezDsR95)

    @Test func theKeysStepSaysTheRealOnesStayHere() {
        let one = BoxStartSummary(agent: "claude", logins: 1, loginNames: ["OPENAI_API_KEY"])
        #expect(BoxStartLine.keysDetail(one, keys: 1) == "OPENAI_API_KEY as a stand-in · the real one stays here")
        #expect(BoxStartLine.keysDetail(one, keys: 3)
            == "OPENAI_API_KEY, 2 project keys as stand-ins · the real ones stay here")
        #expect(BoxStartLine.keysDetail(BoxStartSummary(agent: "claude"), keys: 0) == "none needed")
        #expect(BoxStartLine.keysDetail(one, keys: 3, short: true) == "3 keys as stand-ins")
    }

    /// The approved page's box start: `4 ready · Resend missing`.
    @Test func theKeysStepCountsTheProjectsKeysAndNamesTheMissing() {
        var summary = BoxStartSummary(agent: "claude")
        summary.projectKeys = 4
        #expect(BoxStartLine.keysDetail(summary, keys: 4) == "4 ready")
        summary.missingKeys = ["Resend"]
        #expect(BoxStartLine.keysDetail(summary, keys: 4) == "4 ready · Resend missing")
        summary.missingKeys = ["Resend", "Exa", "Stripe", "Groq"]
        #expect(BoxStartLine.missingWords(summary) == "Resend, Exa and 2 more missing")
        summary.projectKeys = 0
        summary.missingKeys = ["Resend"]
        #expect(BoxStartLine.keysDetail(summary, keys: 0) == "Resend missing")
        let row = InkLanded(
            "Keys", "4 ready · Resend missing", seconds: 0.1, note: "claude starts either way", amber: "Resend missing")
        #expect(row.text(columns: 80, ink: Ink(plain)).hasPrefix("✓ Keys      4 ready · Resend missing "))
        #expect(row.text(columns: 80, ink: Ink(plain)).hasSuffix(" claude starts either way"))
        let many = BoxStartSummary(agent: "claude", servers: (1...16).map { "s\($0)" })
        #expect(BoxStartLine.serversDetail(many, wall: .linux) == "16 servers")
    }

    @Test func theMCPStepNamesWhatTheBoxReachesThroughRv() {
        let summary = BoxStartSummary(agent: "claude", servers: ["wax"], github: true)
        #expect(BoxStartLine.serversDetail(summary, wall: .linux) == "wax, gh · through rv")
        #expect(BoxStartLine.serversDetail(BoxStartSummary(agent: "claude"), wall: .linux) == nil)
        #expect(BoxStartLine.boxDetail(wall: .linux, cpus: nil, memoryMiB: nil) == "micro-VM · 2 CPUs · 2 GB")
        #expect(BoxStartLine.boxDetail(wall: .linux, cpus: 4, memoryMiB: 8192) == "micro-VM · 4 CPUs · 8 GB")
        #expect(BoxStartLine.boxDetail(wall: .cage, cpus: nil, memoryMiB: nil) == "Mac cage")
    }

    @Test func everyStartEndsOnTheSameReadyLine() {
        let summary = BoxStartSummary(
            agent: "claude", servers: ["wax"], github: true, logins: 1, folder: "~/rv-qa-box")
        let ink = Ink(plain)
        let first = BoxStartLine.ready(
            summary, wall: .linux, keys: 1, seconds: 871, folder: true, next: nil, columns: 80, ink: ink)
        let lines = first.components(separatedBy: "\r\n")
        #expect(lines[0].hasPrefix("✓ Ready     micro-VM · rv-qa-box · 1 key · wax, gh "))
        #expect(lines[0].hasSuffix(" 14m 31s"))
        #expect(lines[1] == "  Ctrl-] d steps away · rv undo rewinds a turn")
        let again = BoxStartLine.ready(
            summary, wall: .linux, keys: 1, seconds: 0.8, folder: false, next: "rv secrets add", columns: 56, ink: ink)
        #expect(again == "✓ Ready     micro-VM · 1 key · wax, gh [0.8s]\r\n"
            + "  Ctrl-] d steps away · rv undo rewinds a turn\r\n  > rv secrets add\r\n")
    }
}
