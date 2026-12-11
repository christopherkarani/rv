import Foundation
import RVIsolation
import RVMCP
import Testing
@testable import RVCLI

@Suite("rv claude's one start line")
struct BoxStartLineTests {
    let plain = BoxInk.palette(isTerminal: false, environment: [:])

    @Test func oneLineNamesTheWallServersGhKeysAndTime() {
        let summary = BoxStartSummary(agent: "claude", servers: ["wax"], github: true, logins: 1)
        let line = BoxStartLine.text(
            summary, wall: .linux, keys: 2, seconds: 0.84, firstStart: false, next: nil, palette: plain)
        #expect(line == "◆ rv claude · boxed · micro-VM · wax, gh, 2 keys ready · 0.8 s\n")
    }

    @Test func aBoxWithNothingWiredIsJustReady() {
        let summary = BoxStartSummary(agent: "agy")
        #expect(BoxStartLine.text(summary, wall: .cage, keys: 0, seconds: 12.4, firstStart: false, next: nil, palette: plain)
            == "◆ rv agy · boxed · Mac cage · ready · 12 s\n")
        // Mac-only servers are only bridged into the micro-VM.
        let withServers = BoxStartSummary(agent: "codex", servers: ["wax"])
        #expect(BoxStartLine.text(withServers, wall: .cage, keys: 1, seconds: 75, firstStart: false, next: nil, palette: plain)
            == "◆ rv codex · boxed · Mac cage · 1 key ready · 1m 15s\n")
    }

    @Test func onlyWhatNeedsYouFollowsTheLine() {
        let summary = BoxStartSummary(agent: "claude")
        let text = BoxStartLine.text(
            summary, wall: .linux, keys: 0, seconds: 1, firstStart: true, next: "rv login connect claude", palette: plain)
        #expect(text.split(separator: "\n").count == 4)
        #expect(text.contains("Ctrl-] d steps away"))
        // The first start says once what rv undo can't take back.
        #expect(text.contains("rv undo can't take back pushes, API calls or uploads"))
        #expect(BoxStartLine.text(summary, wall: .cage, keys: 1, seconds: 1, firstStart: false, next: nil, palette: plain)
            .contains("rv undo") == false)
        #expect(text.hasSuffix("→ rv login connect claude\n"))
    }

    /// Started below the project, the line names the folder it boxed.
    @Test func theLineNamesTheBoxedFolderWhenItIsNotTheCwd() {
        let below = BoxAgentFrontDoor.startSummary(
            agent: "claude", wall: .linux, held: [], servers: [], keys: nil, started: ContinuousClock.now,
            project: "/Users/me/mono", directory: "/Users/me/mono/app", home: "/Users/me")
        #expect(BoxStartLine.text(below, wall: .linux, keys: 0, seconds: 0.5, firstStart: false, next: nil, palette: plain)
            == "◆ rv claude · ~/mono · boxed · micro-VM · ready · 0.5 s\n")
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

    @Test func codexAndAgyPickUpTheirOwnConfigsServers() {
        func entry(_ name: String, host: MCPHost, path: String) -> MCPHostEntry {
            MCPHostEntry(host: host, scope: .user, configPath: path, name: name, transport: .stdio(command: "/Users/me/bin/\(name)", args: []))
        }
        let entries = [
            entry("wax", host: .codex, path: "/Users/me/.codex/config.toml"),
            entry("cl", host: .claudeCode, path: "/Users/me/.claude.json"),
            entry("cli", host: .antigravity, path: "/Users/me/.gemini/config/mcp_config.json"),
            entry("app", host: .antigravity, path: "/Users/me/.gemini/antigravity/mcp_config.json"),
        ]
        #expect(BoxMCPPickup.candidates(entries: entries, configured: [], declined: [], source: .of(.codex)) == ["wax"])
        #expect(BoxMCPPickup.candidates(entries: entries, configured: [], declined: [], source: .of(.agy)) == ["cli"])
        #expect(BoxMCPPickup.candidates(entries: entries, configured: [], declined: []) == ["cl"])
        #expect(BoxMCPPickup.bridged(entries: entries, configured: ["cli"], source: .of(.agy)) == ["cli"])
    }
}
