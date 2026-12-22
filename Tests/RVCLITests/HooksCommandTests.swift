import ArgumentParser
import Foundation
import Testing
import RVDomain
import RVHistory
import RVPolicy
import RVPresentation
import RVTheme
@testable import RVCLI

/// `rv hooks` (Chris, 2026-12-21): the board, one agent's page, and turning
/// stops on, to watch or off for one agent.
struct HooksCommandTests {
    static let utc = TimeZone(identifier: "UTC")!
    /// 14:12 UTC.
    static let t0 = Date(timeIntervalSince1970: 1_764_252_720)
    static let owner = HostModeRequester(atTerminal: true, callingHosts: [])
    static let agent = HostModeRequester(atTerminal: false, callingHosts: [.claude])

    private final class OwnerProbe: @unchecked Sendable {
        private(set) var asked: [String] = []
        let allow: Bool
        init(allow: Bool = true) { self.allow = allow }
        func check(_ summary: String) async throws -> String {
            asked.append(summary)
            guard allow else { throw AllowOnceAuthError.required }
            return OwnerConfirmation.testAuthorization
        }
    }

    // MARK: Words

    @Test func words_readAsRequests() throws {
        func parse(_ line: String) throws -> HooksRequest {
            try HooksRequest.parse(line.split(separator: " ").map(String.init)).get()
        }
        #expect(try parse("") == .board)
        #expect(try parse("claude") == .page(.claude))
        #expect(try parse("agy off") == .set(.off, .antigravity, lasting: nil))
        #expect(try parse("codex watch 30m") == .set(.watch, .codex, lasting: 1800))
        #expect(try parse("all watch") == .all(.watch, lasting: nil))
        #expect(try parse("all") == .board)
        #expect(try parse("off") == .pick(.off, lasting: nil))
        #expect(try parse("fix") == .fix)
        #expect(CommandAlias.expanded(["agents", "codex", "on"]) == ["hooks", "codex", "on"])
    }

    @Test(arguments: ["nope", "claude maybe", "claude on 30m", "claude watch 2h", "claude watch 30m now"])
    func wrongWords_areRefused(_ line: String) {
        #expect(throws: HooksRequest.Refusal.self) {
            _ = try HooksRequest.parse(line.split(separator: " ").map(String.init)).get()
        }
    }

    // MARK: Board

    @Test func page_fitsTheTerminal() throws {
        let keys = (1...6).map { "A_RATHER_LONG_PROVIDER_API_KEY_\($0)" }
        let facts = Self.facts()
        for width in [80, 110] {
            let extras = HooksPage.Extras(
                settingsPath: "~/.claude/settings.json", stops: ["Files", "Git"],
                mcpThroughRV: ["a-long-server-name-one", "a-long-server-name-two", "a-long-server-name-three"],
                mcpDirect: ["figma"], keys: keys, changes: [])
            let text = HooksPage.screen(
                try #require(facts.agent(.claude)), facts, extras, now: Self.t0, timeZone: Self.utc, width: width)
                .render(Ink(colorOffPalette), width: width)
            #expect(text.split(separator: "\n").allSatisfy { $0.count <= width }, "\(text)")
            #expect(text.contains("A_RATHER_LONG_PROVIDER_API_KEY_1 · "))
            #expect(text.contains(" more · stand-ins only"))
        }
        #expect(HooksPage.list(["ABCDEFGHIJ"], shown: 4, room: 6) == "ABCDE…")
    }

    private static func facts() -> HooksFacts {
        HooksFacts(agents: [
            .init(host: .claude, wiring: .wired, mode: .block, proof: .init(at: t0.addingTimeInterval(-120), stopped: true),
                  lastCall: t0, today: .init(ran: 412, stopped: 3)),
            .init(host: .pi, wiring: .wired, mode: .block,
                  timedWatch: GuardWindow(startingAt: t0, lasting: 1800), today: .init(ran: 40, wouldStop: 1)),
            .init(host: .codex, wiring: .wired, mode: .block, proof: .init(at: t0, stopped: true)),
            .init(host: .grok, wiring: .broken, mode: .block),
            .init(host: .cursor, wiring: .absentFile, mode: .off),
            .init(host: .muse, wiring: .missing, mode: .block),
        ])
    }

    @Test func board_showsOneStateForEachAgent() {
        let text = HooksBoard.board(Self.facts(), now: Self.t0, timeZone: Self.utc).render(Ink(colorOffPalette))
        #expect(text == """
            ◆ rv hooks · on · 1 of 5 stopping

              ● Claude Code   on            proved 2m ago     today 412 ran · 3 stopped
              ○ Cursor        off           rv isn't in this agent
              ◐ Pi            watching      until 14:42       today 40 ran · 1 would stop
              ◐ Codex         needs you     no calls yet: in Codex, type /hooks and trust rv
              ✕ Grok          old hook      from an older rv, or changed

              Not here  Muse

            > Put the hooks back: rv hooks fix

            """)
    }

    @Test func state_followsTheLadderRvdUses() throws {
        var facts = Self.facts()
        var claude = try #require(facts.agent(.claude))
        #expect(facts.state(claude) == .on)
        facts.observesAll = true
        #expect(facts.state(claude) == .watching)
        // A team pin outranks everything the owner set.
        facts.teamPin = true
        claude.mode = .off
        #expect(facts.state(claude) == .on)
        // A proof that didn't stop is never shown as on.
        claude.proof = .init(at: Self.t0, stopped: false)
        #expect(facts.state(claude) == .unproved)
    }

    @Test func json_saysModeAndStateApart() throws {
        let document = HooksBoard.document(Self.facts(), only: .codex)
        let row = try #require(document.agents.first)
        #expect(document.agents.count == 1)
        #expect(row.mode == "on")
        #expect(row.state == .needsYou)
        #expect(document.needsPerson)
        #expect(HooksBoard.document(Self.facts()).next == "rv hooks fix")
    }

    @Test func page_showsWhatRvDoesForOne() throws {
        let facts = Self.facts()
        let extras = HooksPage.Extras(
            settingsPath: "~/.claude/settings.json", stops: ["Files", "Git"], mcpThroughRV: ["wax"], mcpDirect: ["figma"],
            keys: ["OPENAI_API_KEY"], changes: [.init(at: Self.t0, to: "block", owner: false)])
        let text = HooksPage.screen(try #require(facts.agent(.claude)), facts, extras, now: Self.t0, timeZone: Self.utc)
            .render(Ink(colorOffPalette))
        #expect(text == """
            ◆ rv Claude Code · on

              Hook    ✓ proved 2m ago  ~/.claude/settings.json
              Stops   Files · Git  same for every agent
              Today   412 ran · 3 stopped
              MCP     wax through rv · 1 not through rv
              Keys    OPENAI_API_KEY · stand-ins only

              Recent changes
              14:12  set on

            > What it ran: rv log --host claude

            """)
    }

    // MARK: Changing it

    @Test(arguments: [HookSetting.watch, .off])
    func agent_canNeverTurnItDown_andIsNeverPrompted(_ setting: HookSetting) async throws {
        try await withHome { home, environment in
            let probe = OwnerProbe()
            let one = await HooksChange.set(
                setting, for: .claude, env: environment, requester: Self.agent, authenticate: probe.check)
            let all = await HooksChange.all(
                .watch, env: environment, requester: Self.agent, authenticate: probe.check)
            for outcome in [one, all] {
                #expect(outcome.exitCode == 77)
                #expect(outcome.stdout.isEmpty)
                #expect(outcome.stderr.contains("Only you can turn rv down"))
            }
            #expect(probe.asked.isEmpty)
            #expect(FileManager.default.fileExists(atPath: store(home).configFile.path) == false)
        }
    }

    @Test func refusedOwnerCheck_changesNothing() async throws {
        try await withHome { home, environment in
            for seconds in [nil, 1800.0] {
                let probe = OwnerProbe(allow: false)
                let outcome = await HooksChange.set(
                    .watch, for: .codex, lasting: seconds, env: environment, requester: Self.owner, authenticate: probe.check)
                #expect(outcome.exitCode == 77)
                #expect(probe.asked.count == 1)
            }
            let config = try #require(store(home).readGuardConfig())
            #expect(config.hosts[.codex] == nil)
            #expect(config.timedWatches.isEmpty)
        }
    }

    @Test func timedWatch_watchesOneAgentThenStopsAgainByItself() async throws {
        try await withHome { home, environment in
            let probe = OwnerProbe()
            let outcome = await HooksChange.set(
                .watch, for: .codex, lasting: 1800, env: environment, requester: Self.owner, now: { Self.t0 },
                timeZone: Self.utc, authenticate: probe.check)
            #expect(outcome.exitCode == 0)
            #expect(outcome.stdout.contains("Codex is watching until 14:42"))
            #expect(probe.asked == ["let every command run in Codex for 30 min"])
            let config = try #require(store(home).readGuardConfig())
            func mode(_ host: HookHost, _ after: TimeInterval) -> GuardMode {
                GuardModeResolution.resolve(config, host: host, environment: [:], now: Self.t0.addingTimeInterval(after))
            }
            #expect(mode(.codex, 60) == .observe)
            #expect(mode(.claude, 60) == .enforce)
            #expect(mode(.codex, 1800) == .enforce)
            #expect(mode(.codex, -60) == .enforce)
        }
    }

    @Test func on_needsNobody_andEndsATimedWatch() async throws {
        try await withHome { home, environment in
            let setup = OwnerProbe()
            for seconds in [1800.0, nil] {
                _ = await HooksChange.set(
                    .watch, for: .codex, lasting: seconds, env: environment, requester: Self.owner, authenticate: setup.check)
            }
            #expect(store(home).readGuardConfig()?.hosts[.codex] == .observe)
            let probe = OwnerProbe()
            let outcome = await HooksChange.set(
                .on, for: .codex, env: environment, requester: Self.owner, authenticate: probe.check)
            #expect(outcome.exitCode == 0)
            #expect(probe.asked.isEmpty)
            let config = try #require(store(home).readGuardConfig())
            #expect(config.hosts[.codex] == .block)
            #expect(config.timedWatches.isEmpty)
        }
    }

    @Test func on_saysWhenTheHookIsStillMissing() async throws {
        try await withHome { home, environment in
            try FileManager.default.createDirectory(
                at: home.appendingPathComponent(".claude", isDirectory: true), withIntermediateDirectories: true)
            let outcome = await HooksChange.set(
                .on, for: .claude, env: environment, requester: Self.owner, authenticate: OwnerProbe().check)
            #expect(outcome.exitCode == 0)
            #expect(outcome.stdout.contains("Claude Code is set to on, but rv's hook isn't in place"))
            #expect(outcome.stdout.contains("rv hooks fix"))
        }
    }

    @Test func teamPin_beatsTheOwner() async throws {
        try await withHome { _, base in
            var environment = base
            environment.managedEnforce = { _ in true }
            let probe = OwnerProbe()
            for seconds in [nil, 600.0] {
                let outcome = await HooksChange.set(
                    .watch, for: .claude, lasting: seconds, env: environment, requester: Self.owner, authenticate: probe.check)
                #expect(outcome.exitCode == 77)
                #expect(outcome.stderr.contains("Your team keeps rv stopping"))
            }
            #expect(probe.asked.isEmpty)
        }
    }

    @Test func replacedFile_isNeverWrittenOver() {
        let taken: Set = ["/x/a.before-rv", "/x/a.before-rv-2"]
        #expect(HooksFix.keptPath("/x/a") { _ in false } == "/x/a.before-rv")
        #expect(HooksFix.keptPath("/x/a", exists: taken.contains) == "/x/a.before-rv-3")
    }

    @Test func proofTimes_keepTheOtherAgents() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rv-proofs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let times = HookProofTimes(configDirectory: directory)
        times.record([HookProofResult(host: .claude, outcome: .proved, milliseconds: 5)], at: Self.t0)
        times.record([HookProofResult(host: .codex, outcome: .timedOut, milliseconds: 5)], at: Self.t0)
        #expect(times.read() == [.claude: .init(at: Self.t0, stopped: true), .codex: .init(at: Self.t0, stopped: false)])
    }

    private func store(_ home: URL) -> HostModeStore {
        HostModeStore(configDirectory: home.appendingPathComponent(".config/rv", isDirectory: true))
    }

    private func withHome(_ body: (URL, SetupEnvironment) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-hooks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        try makeExecutable(bin.appendingPathComponent("rv"))
        var environment = env(home: root, launchctl: RecordingLaunchctl(), rvPath: bin.appendingPathComponent("rv").path)
        environment.managedEnforce = { _ in false }
        try await body(root, environment)
    }
}
