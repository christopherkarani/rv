import Foundation
import RVDomain
import RVPresentation
import RVTheme
import Testing
@testable import RVCLI

/// `rv setup` and the agents' own word on rv's hook: a plugin an agent keeps
/// off is turned on, and what waits for the person is said, never counted
/// as guarded.
@Suite("Setup and hook use")
struct SetupHookUseTests {
    /// Agents that answer from a table; turning a plugin on makes its agent
    /// say `on`, unless it is `stuck`.
    final class Agents {
        var uses: [HookHost: HookUse]
        var stuck: Set<HookHost> = []
        private(set) var asked: [[HookHost]] = []
        private(set) var turnedOn: [[HookHost]] = []
        private(set) var forgotten: [[HookHost]] = []
        var whenForgotten: () -> Void = {}

        init(_ uses: [HookHost: HookUse]) { self.uses = uses }

        func join(_ environment: inout SetupEnvironment) {
            environment.hookUse = { [self] hosts in
                asked.append(hosts)
                return uses.filter { hosts.contains($0.key) }
            }
            environment.turnOnPlugins = { [self] hosts in
                turnedOn.append(hosts)
                for host in hosts where stuck.contains(host) == false { uses[host] = .on }
            }
            environment.forgetPlugins = { [self] hosts in
                forgotten.append(hosts)
                whenForgotten()
            }
        }
    }

    private func withAgents(
        _ hosts: [HookHost], _ uses: [HookHost: HookUse],
        _ body: (inout SetupEnvironment, OwnedPaths, Agents) throws -> Void
    ) throws {
        try withTempHome { home, layout, launchctl in
            for host in hosts {
                try FileManager.default.createDirectory(
                    atPath: layout.hostAdapter(for: host).detectionDirectory, withIntermediateDirectories: true)
            }
            var environment = env(
                home: home, launchctl: launchctl, rvPath: try DoctorProofTests.installRv(home: home, answer: "{}"))
            environment.proof = { .stopped() }
            environment.managedEnforce = { _ in false }
            let agents = Agents(uses)
            agents.join(&environment)
            try body(&environment, layout, agents)
        }
    }

    private static let untrusted = HookUse.off(.untrusted(changed: false))

    @Test func aPluginThatIsOffIsTurnedOnAndAskedAgain() throws {
        try withAgents([.hermes, .openclaw, .grok], [.hermes: .off(.pluginOff), .openclaw: .on, .grok: .cannotAsk]) { env, _, agents in
            let report = try SetupRun.perform(env, force: false, guardRequest: .keep, phases: &quiet).report
            #expect(agents.turnedOn == [[.hermes]])
            #expect(agents.asked == [[.grok, .openclaw, .hermes], [.hermes]])
            #expect(report.notAsking.isEmpty)
            #expect(report.uses[.hermes] == .on)
        }
    }

    @Test func aPluginThatStaysOffIsSaid() throws {
        try withAgents([.openclaw], [.openclaw: .off(.pluginOff)]) { env, _, agents in
            agents.stuck = [.openclaw]
            let outcome = SetupRun.setup(env)
            #expect(agents.turnedOn == [[.openclaw]])
            #expect(outcome.exitCode == 0)
            #expect(outcome.stderr == """
                rv setup: OpenClaw isn't asking rv. rv's plugin is installed, and OpenClaw keeps a new plugin off until it is turned on.
                fix: openclaw plugins enable rv-guard

                """)
        }
    }

    @Test func jsonNamesTheAgentsThatDontAsk() throws {
        try withAgents([.codex, .grok], [.codex: Self.untrusted, .grok: .cannotAsk]) { env, _, _ in
            let outcome = SetupRun.setup(env, json: true)
            let root = try #require(try JSONSerialization.jsonObject(with: Data(outcome.stdout.utf8)) as? [String: Any])
            #expect(root["not_asking"] as? [String: String] == ["codex": "in Codex, type /hooks and trust rv"])
            #expect(root["hosts"] as? [String: String] == ["codex": "wired", "grok": "wired"])
            #expect(outcome.exitCode == 0)
            // Every agent asks: the key is left out.
            env.hookUse = { _ in [.codex: .on] }
            #expect(SetupRun.setup(env, json: true).stdout.contains("not_asking") == false)
        }
    }

    /// A fresh install: Codex holds rv's hook and won't run it before the
    /// person trusts it, so rv doesn't call it guarded.
    @Test func aFreshInstallCountsOnlyAgentsThatAsk() throws {
        try withAgents([.codex, .pi], [.codex: Self.untrusted, .pi: .cannotAsk]) { env, layout, _ in
            let outcome = SetupRun.setup(env, appearance: .pretty(colorOffPalette), ceremonyKind: .install)
            #expect(outcome.stdout.contains("✓ Guarding 1 agent        Pi\n"), "\(outcome.stdout)")
            #expect(outcome.stdout.contains("✓ rv is guarding 1 of 2 agents"))
            #expect(outcome.stdout.contains("\n◐ Codex asks once: in Codex, type /hooks and trust rv\n"))
            #expect(outcome.stderr.isEmpty)
            // Its hook is in place all the same: gone later, it reads as lost.
            let recorded = GuardedAgents.read(layout: layout, files: FileOps(fileManager: .default))
            #expect(recorded?.hosts == [.codex, .pi])
        }
    }

    /// Codex says it runs the hook: nothing is left to do in Codex.
    @Test func anAgentThatSaysItAsksGetsNoStep() throws {
        try withAgents([.codex], [.codex: .on]) { env, _, _ in
            let outcome = SetupRun.setup(env, appearance: .pretty(colorOffPalette), ceremonyKind: .install)
            #expect(outcome.stdout.contains("Codex asks") == false, "\(outcome.stdout)")
            #expect(outcome.stdout.contains("✓ rv is guarding \(SetupScreenWords.machine)"))
        }
        // One rv couldn't ask keeps the step Codex is known for.
        try withAgents([.codex], [:]) { env, _, _ in
            let outcome = SetupRun.setup(env, appearance: .pretty(colorOffPalette), ceremonyKind: .install)
            #expect(outcome.stdout.contains("◐ Codex asks once: in Codex, type /hooks and trust rv"))
        }
    }

    /// An upgrade that rewrites Codex's hook costs its trust.
    @Test func anUpgradeSaysWhoAsksAgain() throws {
        try withAgents([.codex], [.codex: .on]) { env, _, agents in
            _ = SetupRun.setup(env)
            agents.uses[.codex] = .off(.untrusted(changed: true))
            let outcome = SetupRun.setup(
                env, appearance: .pretty(colorOffPalette), ceremonyKind: .upgrade(from: "0.4.0"))
            #expect(outcome.stdout.contains("is guarding 0 of 1 agent"), "\(outcome.stdout)")
            #expect(outcome.stdout.contains("◐ Codex asks again: in Codex, type /hooks and trust rv"))
        }
    }

    @Test func aNewAgentThatDoesntAskIsNotGuardedYet() throws {
        try withAgents([.grok], [:]) { env, layout, agents in
            _ = SetupRun.setup(env)
            try FileManager.default.createDirectory(atPath: layout.codexDirectory, withIntermediateDirectories: true)
            agents.uses = [.codex: Self.untrusted]
            let outcome = SetupRun.setup(env, appearance: .pretty(colorOffPalette))
            #expect(outcome.stdout.contains("◐ New agent: Codex, not guarded yet"), "\(outcome.stdout)")
            #expect(outcome.stdout.contains("◆ rv is guarding 1 of 2 agents"))
            #expect(outcome.stdout.contains("> Every agent: rv setup --details"))
        }
    }

    /// Claude Code can't read its settings file, and neither can rv: that is
    /// a broken file, not another tool's hook, and `--force` wouldn't help.
    @Test func aFileTheAgentRefusesIsNotAnotherToolsHook() throws {
        try withAgents([.claude], [:]) { env, layout, agents in
            try "{ \"hooks\": ".write(toFile: layout.claudeSettings, atomically: true, encoding: .utf8)
            agents.uses = [.claude: .off(.refused(file: "~/.claude/settings.json", why: "Invalid or malformed JSON"))]
            let outcome = SetupRun.setup(env, appearance: .pretty(colorOffPalette))
            #expect(outcome.stdout.contains("another tool owns its hook") == false, "\(outcome.stdout)")
            #expect(outcome.stdout.contains("◐ Claude Code isn't asking rv: fix it, then check with: claude doctor"))
            #expect(outcome.stdout.contains("◆ rv is guarding 0 of 1 agent"))
            // Any other word about a slot rv can't read is not counted.
            agents.uses = [.claude: .off(.setting("disableAllHooks", file: "~/.claude/settings.json"))]
            let other = SetupRun.setup(env, appearance: .pretty(colorOffPalette))
            #expect(other.stdout.contains("◐ Claude: another tool owns its hook"), "\(other.stdout)")
        }
    }

    @Test func detailsAskWithoutTurningAnythingOn() throws {
        try withAgents([.codex, .hermes, .pi], [.codex: .on, .pi: .cannotAsk]) { env, _, agents in
            _ = SetupRun.setup(env)
            agents.uses = [.codex: Self.untrusted, .hermes: .off(.pluginOff)]
            let text = try SetupDetails.live(env: env, palette: colorOffPalette)
            #expect(text.contains("◐ Codex        isn't asking rv · in Codex, type /hooks and trust rv\n"), "\(text)")
            #expect(text.contains("◐ Hermes       isn't asking rv · hermes plugins enable rv-guard\n"))
            #expect(text.contains("✓ Pi           guarded\n"))
            #expect(agents.turnedOn.isEmpty)
        }
    }

    // MARK: - The agent watch

    @Test func theAgentWatchAsksOnlyWhatItWroteAndSaysWhatWaits() throws {
        try withAgents([.grok], [:]) { env, layout, agents in
            _ = SetupRun.setup(env)
            try FileManager.default.createDirectory(atPath: layout.codexDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: layout.hermesDirectory, withIntermediateDirectories: true)
            agents.uses = [.codex: Self.untrusted, .hermes: .off(.pluginOff), .grok: .off(.notListed)]
            let before = agents.asked.count
            env.serviceAnswersNow = { true }
            #expect(SetupRun.background(env) == SetupOutcome(stdout: "", exitCode: 0))
            #expect(agents.asked.dropFirst(before).map(Set.init) == [[.codex, .hermes], [.hermes]])
            #expect(agents.turnedOn == [[.hermes]])
            let notes = AgentWatch.Note.take(layout: layout, files: FileOps(fileManager: .default))
            #expect(notes == ["Found Codex: in Codex, type /hooks and trust rv", "Now guarding Hermes"])
        }
    }

    @Test func whatTheWatchNotes() {
        let off = HookOff.untrusted(changed: true)
        #expect(SetupChange.newAgent(.codex).note(off: nil) == "Now guarding Codex")
        #expect(SetupChange.newAgent(.openclaw).note(off: .pluginOff) == "Found OpenClaw: openclaw plugins enable rv-guard")
        #expect(SetupChange.putBack(.codex, why: nil).note(off: nil) == "Put back Codex's hook")
        #expect(SetupChange.putBack(.codex, why: nil).note(off: off) == "Put back Codex's hook: in Codex, type /hooks and trust rv")
        #expect(SetupChange.fixed(.codex).note(off: off) == "Fixed Codex's hook: in Codex, type /hooks and trust rv")
        #expect(SetupChange.updated(.codex).note(off: nil) == nil)
        #expect(SetupChange.updated(.codex).note(off: off) == "Codex asks again: in Codex, type /hooks and trust rv")
    }

    // MARK: - One agent on or off, and uninstall

    @Test func hostModeSaysWhenTheAgentStillDoesntAsk() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rv-host-use-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try makeExecutable(home.appendingPathComponent("rvd"))
        let layout = OwnedPaths(home: testHomeDirectory(home.path))
        try FileManager.default.createDirectory(atPath: layout.codexDirectory, withIntermediateDirectories: true)
        var environment = env(
            home: home, launchctl: RecordingLaunchctl(), rvPath: try DoctorProofTests.installRv(home: home, answer: "{}"))
        environment.managedEnforce = { _ in false }
        let agents = Agents([.codex: Self.untrusted])
        agents.join(&environment)
        _ = SetupRun.setup(environment)
        let owner = HostModeRequester(atTerminal: true, callingHosts: [])
        for json in [false, true] {
            let off = await HostModeRun.setMode(.off, for: .codex, env: environment, json: false, requester: owner) { .test }
            #expect(off.stdout == "codex  off  absent-file\n", "\(off)")
            let on = await HostModeRun.setMode(.block, for: .codex, env: environment, json: json, requester: owner) { .test }
            #expect(on.exitCode == 0)
            #expect(on.stdout == (json
                ? #"{"host":"codex","mode":"block","not_asking":"in Codex, type /hooks and trust rv","schema":"rv.host-mode.v1","wiring":"wired"}"#
                    + "\n"
                : "codex  block  wired\n  Codex asks once: in Codex, type /hooks and trust rv\n"), "\(on)")
        }
    }

    /// Taking rv out of OpenClaw's settings needs the plugin still there.
    @Test func uninstallTakesThePluginOutOfTheSettingsFirst() throws {
        try withAgents([.openclaw, .grok], [.openclaw: .on]) { env, layout, agents in
            _ = SetupRun.setup(env)
            #expect(FileManager.default.fileExists(atPath: layout.openClawPlugin))
            var present: [Bool] = []
            agents.whenForgotten = { present.append(FileManager.default.fileExists(atPath: layout.openClawPlugin)) }
            #expect(SetupRun.uninstall(env).exitCode == 0)
            #expect(agents.forgotten == [[.grok, .openclaw]])
            #expect(present == [true])
            #expect(FileManager.default.fileExists(atPath: layout.openClawPlugin) == false)
        }
    }

    private var quiet: QuietSetupPhases {
        get { QuietSetupPhases() }
        nonmutating set {}
    }
}
