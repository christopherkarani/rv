import ArgumentParser
import Foundation
import Testing
import RVDomain
import RVHistory
import RVHooks
import RVPolicy
import RVTheme
@testable import RVCLI

/// `rv observe on|off` (18 Dec 2026): nothing stops, would-stops are
/// logged. On takes the owner check at a terminal; agents can't.
struct ObserveCommandTests {
    static let utc = TimeZone(identifier: "UTC")!
    /// 18:40 UTC, 18 Dec 2026.
    static let t0 = Date(timeIntervalSince1970: 1_797_619_200)
    static let owner = HostModeRequester(atTerminal: true, callingHosts: [])

    private final class OwnerProbe: @unchecked Sendable {
        private(set) var summaries: [String] = []
        let allow: Bool
        init(allow: Bool) { self.allow = allow }
        func check(_ summary: String) async throws -> String {
            summaries.append(summary)
            guard allow else { throw AllowOnceAuthError.required }
            return OwnerConfirmation.testAuthorization
        }
    }

    @Test func registeredWithHelpTopic() {
        let names = RV.configuration.subcommands.map { $0.configuration.commandName }
        #expect(names.contains("observe"))
        #expect(HelpDispatch.topic(arguments: ["observe", "--help"]) == .observe)
    }

    @Test(arguments: ["maybe", "ON", "all", "1"])
    func onlyOnOrOff(_ word: String) {
        #expect(throws: (any Error).self) { _ = try ObserveCommand.parse([word]) }
    }

    @Test func agentCannotTurnItOn_andIsNeverAsked() async throws {
        try await withHome { home, environment in
            let probe = OwnerProbe(allow: true)
            for requester in [HostModeRequester.unattended, HostModeRequester(atTerminal: false, callingHosts: [.claude])] {
                let outcome = await ObserveRun.on(
                    env: environment, requester: requester, now: { Self.t0 }, timeZone: Self.utc,
                    authenticate: probe.check)
                #expect(outcome.exitCode == 77)
                #expect(outcome.stderr.hasPrefix("rv observe on "))
            }
            #expect(probe.summaries.isEmpty)
            #expect(store(home).readGuardConfig()?.observesAll != true)
        }
    }

    /// The refusal says which it was and what the owner does instead;
    /// values are never shown, only names.
    @Test func refusalNamesTheCause() {
        let claude = HostModeRequester(
            atTerminal: false, callingHosts: [.claude], hasTerminal: true, markerNames: ["CLAUDECODE"])
        #expect(ObserveRun.notAtTerminal(claude) == """
            rv observe on won't ask for Touch ID here: CLAUDECODE shows this shell was started by Claude Code.
              An agent can't turn observing on. Open a new Terminal window yourself and run:
            > rv observe on

            """)
        let piped = HostModeRequester(atTerminal: false, callingHosts: [], hasTerminal: false)
        #expect(ObserveRun.notAtTerminal(piped).hasPrefix("rv observe on needs a terminal"))
    }

    /// A person's own shell settings never read as an agent (18 Dec 2026:
    /// Chris's own Terminal was refused), so a plain `rv observe on` asks
    /// for Touch ID there.
    @Test func ownShellSettings_areNotAgents_andTheOwnerIsAsked() async throws {
        let settings = [
            "CLAUDE_CODE_USE_BEDROCK": "1", "CLAUDE_CODE_MAX_OUTPUT_TOKENS": "8000", "GROK_API_KEY": "k",
            "OPENCODE_API_KEY": "k", "OPENCODE_CONFIG": "/c", "CURSOR_TRACE_ID": "t", "PI_CODING_AGENT_DIR": "/p",
            "HERMES_MODEL": "m", "MUSE_HOME": "/m", "CODEX_HOME": "/x", "ANTIGRAVITY_API_KEY": "k",
        ]
        #expect(AgentHostMarkers.callingHosts(in: settings).isEmpty)
        #expect(AgentHostMarkers.markerNames(in: settings).isEmpty)
        try await withHome { home, environment in
            let probe = OwnerProbe(allow: true)
            let context = CLIProcess.Context(environment: settings, stdinIsTTY: true, stdoutIsTTY: true)
            let outcome = await CLIProcess.$context.withValue(context) {
                await ObserveRun.on(
                    env: environment, requester: .live(), now: { Self.t0 }, timeZone: Self.utc,
                    authenticate: probe.check)
            }
            #expect(outcome.exitCode == 0)
            #expect(probe.summaries == ["let every command run while rv observes"])
            #expect(store(home).readGuardConfig()?.observesAll == true)
        }
    }

    /// What agents set for their commands still keeps the prompt away.
    @Test(arguments: ["CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CODEX_SANDBOX", "CURSOR_AGENT", "OPENCODE", "PI_CODING_AGENT", "GROK_SESSION"])
    func agentRuntimeMarkers_stillRefuse(_ marker: String) async throws {
        try await withHome { home, environment in
            let probe = OwnerProbe(allow: true)
            let context = CLIProcess.Context(environment: [marker: "1"], stdinIsTTY: true, stdoutIsTTY: true)
            let outcome = await CLIProcess.$context.withValue(context) {
                await ObserveRun.on(
                    env: environment, requester: .live(), now: { Self.t0 }, timeZone: Self.utc,
                    authenticate: probe.check)
            }
            #expect(outcome.exitCode == 77)
            #expect(outcome.stderr.contains(marker))
            #expect(probe.summaries.isEmpty)
            #expect(store(home).readGuardConfig()?.observesAll != true)
        }
    }

    @Test func ownerRefused_nothingWritten() async throws {
        try await withHome { home, environment in
            let outcome = await ObserveRun.on(
                env: environment, requester: Self.owner, now: { Self.t0 }, timeZone: Self.utc,
                authenticate: OwnerProbe(allow: false).check)
            #expect(outcome.exitCode == 77)
            #expect(store(home).readGuardConfig()?.observesAll == false)
        }
    }

    @Test func onStatusOff_roundTrip() async throws {
        try await withHome { home, environment in
            let probe = OwnerProbe(allow: true)
            let on = await ObserveRun.on(
                env: environment, requester: Self.owner, now: { Self.t0 }, timeZone: Self.utc,
                authenticate: probe.check)
            #expect(on.exitCode == 0)
            #expect(on.stdout == """
                ◐ Observing. rv stops nothing until you turn it off.
                  every command   checked as usual, then run
                  would-stops     rv log, with the rule and why
                  rvd down        commands run unchecked, noted in rv doctor
                > rv observe off

                """)
            #expect(probe.summaries == ["let every command run while rv observes"])
            let config = try #require(store(home).readGuardConfig())
            #expect(config.observesAll)
            #expect(config.observeSince == Self.t0)
            // The hook's reading of the same file.
            let bytes = try Data(contentsOf: store(home).configFile)
            #expect(GuardConfig(jsonData: bytes).observesAll)

            let status = ObserveRun.status(environment, json: false, now: Self.t0.addingTimeInterval(60), timeZone: Self.utc)
            #expect(status.stdout == """
                ◆ rv observe · watching · since 18:40 · 0 would-stops

                ◐ Observing. rv stops nothing.

                > Guard again: rv observe off

                """)

            // A second on changes nothing and asks nobody.
            _ = await ObserveRun.on(
                env: environment, requester: Self.owner, now: { Self.t0 }, timeZone: Self.utc,
                authenticate: probe.check)
            #expect(probe.summaries.count == 1)

            let off = ObserveRun.off(environment, now: Self.t0.addingTimeInterval(120))
            #expect(off.exitCode == 0)
            #expect(off.stdout == "✓ ◆ rv is guarding again.\n  While observing: 0 would-stops\n")
            let after = try #require(store(home).readGuardConfig())
            #expect(after.observesAll == false)
            #expect(after.observeSince == nil)
            #expect(ObserveRun.status(environment, json: false).stdout.hasPrefix("◆ rv observe · off · rv is guarding\n"))
        }
    }

    /// The observed rows rvd writes are allowed, with the stop's rule in
    /// `wouldBe`: `off` reads it there and points at `rv doctor`.
    @Test func off_afterAStopOnRvItself_pointsAtDoctor() async throws {
        try await withHome { home, environment in
            _ = await ObserveRun.on(
                env: environment, requester: Self.owner, now: { Self.t0 }, timeZone: Self.utc,
                authenticate: OwnerProbe(allow: true).check)
            let log = DecisionLog(configDirectory: home.appendingPathComponent(".config/rv", isDirectory: true))
            let later = Self.t0.addingTimeInterval(60)
            for (command, rule) in [
                ("sed -i s/a/b/ ~/.config/rv/config.json", "rv.indeterminate:selfProtection"),
                ("git reset --hard", "core.git:reset-hard"),
            ] {
                #expect(log.append(DecisionRecord(
                    time: later, verdict: .allowed, host: .hook(.claude), tool: .bash, command: command,
                    wouldBe: DecisionWouldBe(verdict: .denied, rule: rule)), now: later))
            }
            let status = ObserveRun.status(environment, json: false, now: later, timeZone: Self.utc)
            #expect(status.stdout.contains("18:41  claude  git reset --hard   core.git:reset-hard"))
            let off = ObserveRun.off(environment, now: later)
            #expect(off.stdout == """
                ✓ ◆ rv is guarding again.
                  While observing: 2 would-stops · 1 touched rv itself
                  Check rv is whole:
                > rv doctor

                """)
        }
    }

    /// A row an older rv wrote may hold a secret its redactor didn't know:
    /// `rv observe` and `rv auto` redact again, before they cut the line.
    @Test func aSecretInAnOlderRowIsRedactedWhenPrinted() throws {
        let home = try #require(HomeDirectory(validating: "/Users/me"))
        let deny = DecisionWouldBe(verdict: .denied, rule: "core.judge:laya-block")
        let secret = DecisionRecord(
            time: Self.t0, verdict: .allowed, host: .hook(.claude), tool: .bash,
            command: "curl -H 'Authorization: Bearer sk-live-4f9a8b7c6d5e' https://api.example.com/v1/charges", wouldBe: deny)
        let path = DecisionRecord(
            time: Self.t0, verdict: .allowed, host: .hook(.claude), tool: .file(.read), path: "/Users/me/code/app/.env", wouldBe: deny)
        for record in [secret, path] {
            let rows = [
                ObserveRun.row(record, home: home, timeZone: Self.utc),
                AutoRun.row(record, home: home, ink: Ink(colorOffPalette), timeZone: Self.utc),
            ]
            for row in rows {
                #expect(row.contains("sk-live") == false, "\(row)")
                #expect(row.contains("/Users/me") == false, "\(row)")
            }
        }
    }

    /// `rv pause` and `rv host list` say what `rv observe` says.
    @Test(.enabled(if: noPolicyInstalled)) func otherScreensSayRvIsObserving() async throws {
        try await withHome { _, environment in
            _ = await ObserveRun.on(
                env: environment, requester: Self.owner, now: { Self.t0 }, timeZone: Self.utc,
                authenticate: OwnerProbe(allow: true).check)
            #expect(environment.observing.everything)
            #expect(PauseRun.status(environment, json: false).stdout.contains("rv is observing"))
            #expect(HostModeRun.list(environment, json: false).stdout.contains("rv observe is on"))
            _ = ObserveRun.off(environment)
            #expect(environment.observing == .off)
            #expect(PauseRun.status(environment, json: false).stdout.contains("rv is guarding"))
            #expect(HostModeRun.list(environment, json: false).stdout.contains("rv observe is on") == false)
        }
    }

    @Test func headline_namesTheDayForAnOlderStart() {
        let headline = ObserveRun.headline(
            since: Self.t0, count: 1, now: Self.t0.addingTimeInterval(2 * 86_400), timeZone: Self.utc)
        #expect(headline == "◐ Observing since 18 Dec 18:40 · 1 would-stop. rv stops nothing.")
    }

    /// Status agrees with the hook: a config others can write is not on.
    @Test func groupWritableConfig_isGuarding() async throws {
        try await withHome { home, environment in
            _ = await ObserveRun.on(
                env: environment, requester: Self.owner, now: { Self.t0 }, timeZone: Self.utc,
                authenticate: OwnerProbe(allow: true).check)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o664], ofItemAtPath: store(home).configFile.path)
            #expect(ObserveRun.status(environment, json: false).stdout.hasPrefix("◆ rv observe · off · rv is guarding\n"))
        }
    }

    /// `rv` / `rv status` say watching, not guarding, while observing all.
    @Test func statusHeaderWatchesEveryAgent() {
        let config = GuardConfig(jsonData: Data(#"{"guard":{"observe":"all","hosts":{"claude":"block"}}}"#.utf8))
        #expect(StatusRun.mode(config, host: .claude, pinnedByOrganization: false, observingAll: true) == .observe)
        #expect(StatusRun.mode(config, host: .claude, pinnedByOrganization: true, observingAll: true) == .enforce)
        #expect(StatusRun.mode(config, host: .codex, pinnedByOrganization: false) == .enforce)
    }

    @Test func statusJSON() async throws {
        try await withHome { _, environment in
            let off = ObserveRun.status(environment, json: true)
            #expect(off.stdout.contains(#""observing":false"#))
            #expect(off.stdout.contains(#""schema":"rv.observe.v1""#))
        }
    }

    @Test func ownFilesAreNamed() {
        #expect(ObserveRun.touchesRV("rv.indeterminate:selfProtection"))
        #expect(ObserveRun.touchesRV(RVWiringPaths.ruleID.rawValue))
        #expect(ObserveRun.touchesRV("core.secrets:home-rv-config"))
        #expect(ObserveRun.touchesRV(MCPHostConfigPaths.ruleID.rawValue))
        #expect(ObserveRun.touchesRV("core.git:reset-hard") == false)
    }

    // MARK: The hook's twin of rv.c

    @Test(arguments: [
        ("", Int32(0), false),
        (#"{"permission":"allow"}"#, 0, false),
        (#"{"hookSpecificOutput":{"permissionDecision":"deny"}}"#, 0, true),
        (#"{"hookSpecificOutput":{"permissionDecision":"ask"}}"#, 0, true),
        (#"{"decision":"block","reason":"x"}"#, 2, true),
        ("", 1, true),
    ])
    func hookStops(stdout: String, exitCode: Int32, stops: Bool) {
        #expect(HookObserveAll.stops(HookWire(stdout: stdout, exitCode: exitCode)) == stops)
    }

    @Test func hookAllowIsTheHostsAllow() {
        let cursor = HookObserveAll.allow(host: .cursor, rvdAnswered: true)
        #expect(cursor.stdout.contains(#""permission":"allow""#))
        #expect(cursor.exitCode == 0)
        #expect(cursor.stderr == HookObserveAll.ranMessage + "\n")
        let claude = HookObserveAll.allow(host: .claude, rvdAnswered: false)
        #expect(claude.stdout.isEmpty)
        #expect(claude.stderr == HookObserveAll.uncheckedMessage + "\n")
    }

    @Test func noDaemon_runsUnderObserveAll_andStopsWithout() async {
        let client = ServiceClient(transport: nil)
        let observing = await client.hookEvaluate(host: .claude, stdin: "{}", whenDown: .deny, observesAll: true)
        #expect(observing.exitCode == 0)
        #expect(observing.stdout.isEmpty)
        let guarding = await client.hookEvaluate(host: .claude, stdin: "{}", whenDown: .deny)
        #expect(guarding.stdout.contains(#""permissionDecision":"deny""#))
        // The default stops it too: no transport does not prove rvd absent.
        let unchecked = await client.hookEvaluate(host: .claude, stdin: "{}", whenDown: .allow)
        #expect(unchecked.stdout.contains(#""permissionDecision":"deny""#))
    }

    private func store(_ home: URL) -> HostModeStore {
        HostModeStore(configDirectory: home.appendingPathComponent(".config/rv", isDirectory: true))
    }

    private func withHome(_ body: (URL, SetupEnvironment) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-observe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        try makeExecutable(bin.appendingPathComponent("rv"))
        var environment = env(home: root, launchctl: RecordingLaunchctl(), rvPath: bin.appendingPathComponent("rv").path)
        environment.managedEnforce = { _ in false }
        try await body(root, environment)
    }
}
