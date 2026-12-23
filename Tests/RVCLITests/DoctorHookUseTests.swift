import Foundation
import RVDomain
import RVPresentation
import RVService
import RVTheme
import Testing
@testable import RVCLI

/// `rv doctor` and the agents' own word: a hook that stops `rm -rf ~` when
/// rv runs it is not proof while the agent never runs it.
@Suite("Doctor and hook use")
struct DoctorHookUseTests {
    static let down = ServiceDiagnosticResult.local(ServiceFallbackDiagnostic(cause: .down, corePacksReady: true))

    /// Codex and Claude Code wired, and every proof a stop.
    private func withWired(
        _ hosts: [HookHost], _ body: (URL, OwnedPaths, DoctorEnvironment) throws -> Void
    ) throws {
        try withTempHome { home, layout, launchctl in
            for host in hosts {
                try FileManager.default.createDirectory(
                    atPath: layout.hostAdapter(for: host).detectionDirectory, withIntermediateDirectories: true)
            }
            let rv = try DoctorProofTests.installRv(home: home, answer: "{}")
            #expect(SetupRun.setup(env(home: home, launchctl: launchctl, rvPath: rv)).exitCode == 0)
            var doctor = DoctorEnvironment(
                home: testHomeDirectory(home.path), pathEntries: [], fileManager: .default, launchAgentLoaded: true)
            doctor.proofs = hosts.map { HookProofResult(host: $0, outcome: .proved, milliseconds: 40) }
            try body(home, layout, doctor)
        }
    }

    private func model(_ doctor: DoctorEnvironment) throws -> DoctorViewModel {
        try #require(DoctorRun.run(environment: doctor, diagnostics: Self.down, appearance: .robot).model)
    }

    private func text(_ doctor: DoctorEnvironment, details: Bool = false) -> String {
        DoctorRun.run(
            environment: doctor, diagnostics: Self.down, appearance: .pretty(colorOffPalette), details: details).stdout
    }

    @Test func aProofThroughAHookNobodyAsksIsNoProof() throws {
        try withWired([.claude, .codex]) { _, _, doctor in
            var doctor = doctor
            doctor.answers.uses = [.claude: .on, .codex: .off(.untrusted(changed: false))]
            let model = try model(doctor)
            #expect(model.proofs?.map(\.outcome) == [.proved, .notAsked])
            #expect(model.checks.map(\.id) == ["hook-not-asked-codex"])
            #expect(model.isHealthy == false)
            #expect(DoctorRepair.plan(model) != .setup)
            let shown = text(doctor)
            #expect(shown.contains("✕ Codex isn't asking rv"), "\(shown)")
            #expect(shown.contains("in Codex, type /hooks and trust rv"))
            #expect(shown.contains("1 of 2 proved"))
            // Once: not also as a hook that didn't stop.
            #expect(shown.contains("didn't stop") == false)
        }
    }

    /// A hook that failed keeps its own outcome: that is what to fix first.
    @Test func aFailedProofKeepsItsOwnReason() throws {
        try withWired([.codex]) { _, _, doctor in
            var doctor = doctor
            doctor.proofs = [HookProofResult(host: .codex, outcome: .timedOut, milliseconds: 3000)]
            doctor.answers.uses = [.codex: .off(.switchedOff)]
            let model = try model(doctor)
            #expect(model.proofs?.map(\.outcome) == [.timedOut])
        }
    }

    /// Under `rv observe on` a proof answers allow. The agent that never
    /// asks is still not watched.
    @Test func observingStillNeedsTheAgentToAsk() throws {
        try withWired([.claude, .codex]) { _, _, doctor in
            var doctor = doctor
            doctor.observingAll = true
            doctor.proofs = [.claude, .codex].map { HookProofResult(host: $0, outcome: .answeredAllow, milliseconds: 30) }
            doctor.answers.uses = [.claude: .on, .codex: .off(.untrusted(changed: true))]
            let model = try model(doctor)
            #expect(model.proofs?.map(\.outcome) == [.answeredAllow, .notAsked])
        }
    }

    @Test func noAnswerIsAWarningAndNoWayToAskIsNothing() throws {
        try withWired([.claude, .grok]) { _, _, doctor in
            var doctor = doctor
            doctor.answers.uses = [.claude: .noAnswer, .grok: .cannotAsk]
            let model = try model(doctor)
            #expect(model.checks.map(\.id) == ["hook-unknown-claude"])
            #expect(model.checks.map(\.severity) == [.warn])
            #expect(model.proofs?.allSatisfy(\.isProved) == true)
        }
    }

    @Test func projectFoldersAreOneFinding() throws {
        try withWired([.claude]) { _, _, doctor in
            var doctor = doctor
            doctor.answers.claudeFoldersOff = [("~/app", ".claude/settings.json")]
            let shown = text(doctor)
            #expect(shown.contains("✕ Claude Code isn't asking rv in 1 folder"), "\(shown)")
            #expect(shown.contains("~/app: disableAllHooks in .claude/settings.json"))
            // Off everywhere already says it.
            doctor.answers.uses = [.claude: .off(.setting("disableAllHooks", file: "~/.claude/settings.json"))]
            let model = try model(doctor)
            #expect(model.checks.map(\.id) == ["hook-not-asked-claude"])
        }
    }

    /// A settings file Claude Code refuses is a file to repair, not another
    /// tool's hook to replace.
    @Test func aRefusedFileIsNotCalledAnotherToolsHook() throws {
        try withWired([.claude]) { _, layout, doctor in
            try "{ \"hooks\": ".write(toFile: layout.claudeSettings, atomically: true, encoding: .utf8)
            var doctor = doctor
            doctor.proofs = []
            #expect(text(doctor).contains("hook slot holds another tool's hook"))
            doctor.answers.uses = [.claude: .off(.refused(file: "~/.claude/settings.json", why: "Invalid or malformed JSON"))]
            for details in [false, true] {
                let shown = text(doctor, details: details)
                #expect(shown.contains("another tool") == false, "\(shown)")
                #expect(shown.contains("rv setup --force") == false)
                #expect(shown.contains("Claude Code isn't asking rv"))
            }
            #expect(text(doctor, details: true).contains("settings refused"))
        }
    }

    /// Doctor's one yes turns a plugin on; a trust question stays the
    /// person's.
    @Test func onlyThePluginJoinsTheQuestion() throws {
        try withWired([.hermes, .codex]) { _, _, doctor in
            var doctor = doctor
            doctor.answers.uses = [.hermes: .off(.pluginOff), .codex: .off(.untrusted(changed: false))]
            let plan = try #require(DoctorRepairPlan.plan(try model(doctor)))
            let named = plan.items.filter { $0.contains("Hermes") || $0.contains("Codex") }
            #expect(named == ["Turn on rv's plugin in Hermes"])
        }
    }

    // MARK: - Details

    @Test func detailsSayWhenEachAgentLastAskedAndNeverOfferSetupForAnUnaskedHook() throws {
        try withWired([.claude, .codex]) { _, _, doctor in
            var doctor = doctor
            doctor.now = Date(timeIntervalSince1970: 1_798_000_000)
            doctor.answers.uses = [.codex: .off(.switchedOff)]
            doctor.answers.lastAsked = [.claude: doctor.now]
            let shown = text(doctor, details: true)
            let lines = shown.split(separator: "\n").map(String.init)
            let claude = try #require(lines.first { $0.contains("stopped · 40 ms") })
            #expect(claude.contains(" · last asked rv today at "))
            let codex = try #require(lines.firstIndex { $0.contains("but the agent never asks the hook") })
            #expect(lines[codex].hasSuffix(" · hasn't asked rv in 7 days"))
            #expect(lines[codex + 1].contains("rv setup") == false, "\(shown)")
        }
    }

    // MARK: - The keeper

    /// Only the person can trust a hook or change a file they wrote: the
    /// keeper asks for them once, and heals nothing.
    @Test func theKeeperAsksForThePersonAndHealsNothing() throws {
        try withWired([.codex, .openclaw]) { _, _, doctor in
            var doctor = doctor
            doctor.answers.uses = [.codex: .off(.untrusted(changed: true)), .openclaw: .off(.pluginOff)]
            let items = KeeperPlan.items(try model(doctor), remembered: [.codex, .openclaw])
                .filter { $0.check.hasPrefix("hook") }
            #expect(items == [
                KeeperItem(check: "hook-not-asked-openclaw", words: "OpenClaw isn't asking rv", heal: nil),
                KeeperItem(check: "hook-not-asked-codex", words: "Codex isn't asking rv", heal: nil),
            ])
        }
    }

    /// The settings that decide whether an agent asks wake the keeper.
    @Test func theKeeperWatchesTheSettingsThatDecide() {
        let layout = OwnedPaths(home: testHomeDirectory("/home/u"))
        let watch = SetupRun.keeperWatchPaths(layout: layout, hosts: [.claude, .codex, .hermes, .openclaw])
        for path in [layout.claudeSettings, layout.codexConfig, layout.hermesConfig, layout.openClawConfig] {
            #expect(watch.contains(path), "\(path)")
        }
    }

    // MARK: - Asking

    /// Doctor asks the agents that hold rv's hook, or one rv can't read, and
    /// nobody else.
    @Test func collectAsksTheAgentsThatHoldAHook() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rv-doctor-ask-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try makeExecutable(home.appendingPathComponent("rvd"))
        let layout = OwnedPaths(home: testHomeDirectory(home.path))
        for folder in [layout.codexDirectory, layout.claudeDirectory] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        let rv = try DoctorProofTests.installRv(home: home, answer: "{}")
        #expect(SetupRun.setup(env(home: home, launchctl: RecordingLaunchctl(), rvPath: rv)).exitCode == 0)
        try "{".write(toFile: layout.claudeSettings, atomically: true, encoding: .utf8)
        // Found, and rv's hook is not in it yet.
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)

        var doctor = DoctorEnvironment(
            home: testHomeDirectory(home.path), pathEntries: [], fileManager: .default, launchAgentLoaded: true)
        doctor.askAgents = { hosts in
            #expect(Set(hosts) == [.claude, .codex])
            return AgentAnswers(uses: [
                .codex: .off(.untrusted(changed: false)), .claude: .off(.refused(file: "~/.claude/settings.json", why: "broken")),
            ])
        }
        let environment = doctor
        let outcome = await DoctorRun.collect(
            environment: { environment }, client: ServiceClient.probing(home: testHomeDirectory(home.path)),
            appearance: .robot)
        #expect(outcome?.model?.checks.map(\.id).filter { $0.hasPrefix("hook-not-asked") }
            == ["hook-not-asked-claude", "hook-not-asked-codex"])
    }
}
