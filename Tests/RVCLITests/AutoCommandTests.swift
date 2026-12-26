import ArgumentParser
import Foundation
import Synchronization
import Testing
import RVDomain
import RVHistory
import RVPolicy
import RVPresentation
import RVService
import RVTheme
import RVTUI
@testable import RVCLI
import RVHistory
import RVIPC

/// `rv auto on|off` (18 Dec 2026, mockup
/// https://claude.ai/artifact/AS6FMaqvkJC2gZtxqsKrGE): the judge's switch
/// is `judge.mode`; on needs nothing, off is the owner's at a terminal, and
/// an on whose judge does not answer leaves the switch as it was.
struct AutoCommandTests {
    static let utc = TimeZone(identifier: "UTC")!
    /// 18:40 UTC, 18 Dec 2026.
    static let t0 = Date(timeIntervalSince1970: 1_797_619_200)
    static let owner = HostModeRequester(atTerminal: true, callingHosts: [])
    static let ink = Ink(colorOffPalette)

    private final class Sink: Sendable {
        private let text = Mutex("")
        func write(_ chunk: String) { text.withLock { $0 += chunk } }
        var value: String { text.withLock { $0 } }
    }

    private final class OwnerProbe: Sendable {
        private let asked = Mutex<[String]>([])
        let allow: Bool
        init(allow: Bool) { self.allow = allow }
        var summaries: [String] { asked.withLock { $0 } }
        func check(_ summary: String) async throws -> OwnerApproval {
            asked.withLock { $0.append(summary) }
            guard allow else { throw AllowOnceAuthError.required }
            return OwnerApproval.test
        }
    }

    // MARK: Command

    @Test func registeredWithHelpTopic() {
        let names = RV.configuration.subcommands.map { $0.configuration.commandName }
        #expect(names.contains("auto"))
        #expect(HelpDispatch.topic(arguments: ["auto", "--help"]) == .auto)
    }

    @Test(arguments: ["maybe", "ON", "shadow", "live", "1"])
    func onlyOnOrOff(_ word: String) {
        #expect(throws: (any Error).self) { _ = try AutoCommand.parse([word]) }
    }

    @Test func stateReadsJudgeMode() {
        #expect(AutoRun.state(GuardConfig()) == .off)
        #expect(AutoRun.state(GuardConfig(judgeMode: .off)) == .off)
        #expect(AutoRun.state(GuardConfig(judgeMode: .shadow)) == .watching)
        #expect(AutoRun.state(GuardConfig(judgeMode: .live)) == .on)
    }

    // MARK: Status

    @Test func status_off_saysWhatAutoDoes() throws {
        try withHome { home in
            let out = AutoRun.status(world(home), ink: Self.ink, json: false)
            #expect(out.exitCode == 0)
            #expect(out.stdout == """
                ◆ rv auto · off

                  Auto is off: rv's rules decide alone. With auto on, rv's on-device model also
                  checks what the rules let through, and stops risky ones.

                  Model   laya-ft-v2 · on this Mac · nothing leaves it

                > Turn it on: rv auto on

                """)
            // 80 columns is first class; a narrow terminal wraps the words, not the table.
            let narrow = AutoRun.status(world(home), ink: Self.ink, json: false, width: 50)
            #expect(narrow.stdout.split(separator: "\n").allSatisfy { $0.count <= 60 }, "\(narrow.stdout)")
            #expect(narrow.stdout.contains("  Auto is off: rv's rules decide alone. With auto\n"))
        }
    }

    @Test func status_off_withoutTheModel_saysOnGetsIt() throws {
        try withHome { home in
            let out = AutoRun.status(world(home, model: false), ink: Self.ink, json: false)
            #expect(out.stdout.contains("  Model   laya-ft-v2 · not on this Mac yet · rv auto on gets it (649 MB)"))
        }
    }

    @Test func status_shadow_isWatchingOnly() throws {
        try withHome { home in
            try writeConfig(home, #"{"judge": {"mode": "shadow"}}"#)
            let out = AutoRun.status(world(home), ink: Self.ink, json: false)
            #expect(out.stdout.hasPrefix("◆ rv auto · watching\n\n  Auto is watching only. It scores and logs; it stops nothing.\n"))
            #expect(out.stdout.hasSuffix("> Let it stop risky commands: rv auto on\n"))
        }
    }

    @Test func status_on_saysSinceAndCounts() throws {
        try withHome { home in
            try writeConfig(home, #"{"judge": {"mode": "live", "since": "2026-12-18T18:10:00Z"}}"#)
            let out = AutoRun.status(world(home), ink: Self.ink, json: false)
            #expect(out.stdout == """
                ◆ rv auto · on · since 18:10 · 0 checked · 0 stopped

                  Nothing stopped yet. rv's model checks what the rules let through.

                > Turn it off: rv auto off · you, with Touch ID

                """)
        }
    }

    @Test func status_unsupported_saysMacOSOnly() throws {
        try withHome { home in
            let out = AutoRun.status(world(home, supported: false), ink: Self.ink, json: false)
            #expect(out.stdout == "◆ rv auto · off\n\n○ Auto isn't on this system yet: rv's model runs on macOS only. rv's rules still guard everything.\n")
            #expect(out.exitCode == 0)
        }
    }

    @Test func status_json() throws {
        try withHome { home in
            try writeConfig(home, #"{"judge": {"mode": "live"}}"#)
            let out = AutoRun.status(world(home), ink: Self.ink, json: true)
            #expect(out.stdout.contains(#""state":"on""#))
            #expect(out.stdout.contains(#""schema":"rv.auto.v1""#))
        }
    }

    // MARK: On

    @Test func on_writesLive_whenTheJudgeAnswers() async throws {
        try await withHome { home in
            let sink = Sink()
            var steps = InkSteps(palette: colorOffPalette, animate: false, write: sink.write)
            let code = await AutoRun.on(world(home, answer: .allow), steps: &steps, json: false, write: { _ in })
            #expect(code == 0)
            let config = try #require(store(home).readGuardConfig())
            #expect(config.judgeMode == .live)
            #expect(config.judgeSince == Self.t0)
            #expect(sink.value.contains("✓ Model found laya-ft-v2 · "))
            #expect(sink.value.contains("✓ Judge ready dev.rv.judge answered"))
            #expect(sink.value.contains("[0ms]") == false)
            #expect(sink.value.contains("✓ Checked a command git remote -v · allowed"))
            #expect(sink.value.contains("✓ Auto is on. rv's model checks what the rules let through."))
            #expect(sink.value.hasSuffix("\n\n> Turn it off: rv auto off · you, with Touch ID\n"))
        }
    }

    /// The judge stopping the harmless check is shown, not hidden.
    @Test func on_showsAFalseStopOnTheCheck() async throws {
        try await withHome { home in
            let sink = Sink()
            var steps = InkSteps(palette: colorOffPalette, animate: false, write: sink.write)
            let code = await AutoRun.on(world(home, answer: .judgeBlock), steps: &steps, json: false, write: { _ in })
            #expect(code == 0)
            #expect(sink.value.contains("◐ Checked a command  git remote -v · stopped, a false stop"))
        }
    }

    /// No answer from the judge: auto stays as it was, shadow included,
    /// and a flat key the owner wrote is not shadowed by a nested one.
    @Test(arguments: [
        (#"{}"#, AutoRun.State.off),
        (#"{"judge": {"mode": "shadow", "engine": "ft"}}"#, .watching),
        (#"{"judge.mode": "shadow"}"#, .watching),
    ])
    func on_putsTheSwitchBack_whenTheJudgeDoesNotAnswer(_ json: String, _ before: AutoRun.State) async throws {
        for answer in [Answer.warming, .rvdDown] {
            try await withHome { home in
                try writeConfig(home, json)
                let sink = Sink()
                var steps = InkSteps(palette: colorOffPalette, animate: false, write: sink.write)
                let code = await AutoRun.on(world(home, answer: answer), steps: &steps, json: false, write: { _ in })
                #expect(code == EX_UNAVAILABLE)
                let config = try #require(store(home).readGuardConfig())
                #expect(AutoRun.state(config) == before)
                #expect(config.judgeSince == nil)
                #expect(sink.value.contains("✕ Judge didn't answer"))
                #expect(sink.value.contains(before == .watching
                    ? "Auto is still watching only. rv's rules still guard." : "Auto stays off. rv's rules still guard."))
                #expect(sink.value.contains("> Find and fix it: rv doctor"))
            }
        }
    }

    @Test func on_unsupported_changesNothing() async throws {
        try await withHome { home in
            let sink = Sink()
            var steps = InkSteps(palette: colorOffPalette, animate: false, write: sink.write)
            let code = await AutoRun.on(world(home, supported: false), steps: &steps, json: false, write: { _ in })
            #expect(code == EX_USAGE)
            #expect(store(home).readGuardConfig()?.judgeMode == nil)
        }
    }

    /// A failed fetch leaves no switch, no bundle and no staging dir.
    @Test func on_failedFetch_changesNothing() async throws {
        try await withHome { home in
            let sink = Sink()
            var steps = InkSteps(palette: colorOffPalette, animate: false, write: sink.write)
            var world = world(home, model: false, answer: .allow)
            world.fetch = JudgeModelFetch(home: homePath(home), download: { _, _, _ in false })
            let code = await AutoRun.on(world, steps: &steps, json: false, write: { _ in })
            #expect(code == EX_UNAVAILABLE)
            #expect(store(home).readGuardConfig()?.judgeMode == nil)
            #expect(sink.value.contains("✕ Couldn't get the model  model.mlpackage/Manifest.json didn't download"))
            #expect(FileManager.default.fileExists(atPath: world.fetch.staging.path) == false)
            #expect(FileManager.default.fileExists(atPath: world.fetch.bundle.path) == false)
        }
    }

    /// A file that is not the pinned one is never installed.
    @Test func fetch_refusesAFileThatIsNotPinned() async throws {
        try await withHome { home in
            let fetch = JudgeModelFetch(home: homePath(home), download: { _, destination, _ in
                (try? Data("not the model".utf8).write(to: destination)) != nil
            })
            let outcome = await fetch.run { _ in }
            #expect(outcome == .verificationFailed(path: "model.mlpackage/Manifest.json"))
            #expect(FileManager.default.fileExists(atPath: fetch.bundle.path) == false)
        }
    }

    @Test func verify_checksSizeThenHash() throws {
        try withHome { home in
            let file = home.appendingPathComponent("f")
            try Data("abc".utf8).write(to: file)
            let abc = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
            #expect(JudgeModelFetch.verify(file, .init(path: "f", sha256: abc, bytes: 3)))
            #expect(JudgeModelFetch.verify(file, .init(path: "f", sha256: abc, bytes: 4)) == false)
            #expect(JudgeModelFetch.verify(file, .init(path: "f", sha256: String(repeating: "0", count: 64), bytes: 3)) == false)
        }
    }

    /// The pins here are the installer's: Scripts/laya/distribution-manifest.json.
    @Test func pinsMatchTheDistributionManifest() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Scripts/laya/distribution-manifest.json"))
        let manifest = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let ft = try #require((manifest["engines"] as? [String: [String: Any]])?["ft"])
        #expect(ft["hf_repo"] as? String == JudgeModelPins.repository)
        #expect(ft["hf_revision"] as? String == JudgeModelPins.revision)
        #expect(ft["bundle_dir"] as? String == JudgeModelPins.bundleDirectory)
        let files = try #require(ft["files"] as? [[String: Any]]).map {
            JudgeModelPins.File(
                path: $0["path"] as? String ?? "", sha256: $0["sha256"] as? String ?? "",
                bytes: ($0["bytes"] as? NSNumber)?.int64Value ?? -1)
        }
        #expect(files == JudgeModelPins.files)
    }

    // MARK: Off

    @Test func agentCannotTurnItOff_andIsNeverAsked() async throws {
        try await withHome { home in
            try writeConfig(home, #"{"judge": {"mode": "live"}}"#)
            let probe = OwnerProbe(allow: true)
            let claude = HostModeRequester(
                atTerminal: false, callingHosts: [.claude], hasTerminal: true, markerNames: ["CLAUDECODE"])
            for requester in [HostModeRequester.unattended, claude] {
                let out = await AutoRun.off(world(home), requester: requester, ink: Self.ink, json: false, authenticate: probe.check)
                #expect(out.exitCode == EX_NOPERM)
            }
            #expect(probe.summaries.isEmpty)
            #expect(store(home).readGuardConfig()?.judgeMode == .live)
            #expect(AutoRun.notAtTerminal(claude, ink: Self.ink) == """
                ✕ rv auto off won't ask for Touch ID here: CLAUDECODE
                  shows this shell was started by Claude Code.

                  Open a new Terminal window yourself and run:
                    rv auto off

                """)
        }
    }

    @Test func ownerTurnsItOff_overAFlatKeyToo() async throws {
        try await withHome { home in
            try writeConfig(home, #"{"judge.mode": "live", "judge": {"since": "2026-12-18T16:35:00Z"}}"#)
            let probe = OwnerProbe(allow: true)
            let out = await AutoRun.off(world(home), requester: Self.owner, ink: Self.ink, json: false, authenticate: probe.check)
            #expect(out.exitCode == 0)
            #expect(probe.summaries == ["turn auto off"])
            let config = try #require(store(home).readGuardConfig())
            #expect(config.judgeMode == .off)
            #expect(config.judgeSince == nil)
            #expect(out.stdout == """
                ✓ Auto is off. rv's rules decide alone.
                  While on  0 checked · 0 stopped · 2h 05m

                > Turn it on: rv auto on

                """)
        }
    }

    @Test func ownerSaysNo_autoStaysOn() async throws {
        try await withHome { home in
            try writeConfig(home, #"{"judge": {"mode": "live"}}"#)
            let out = await AutoRun.off(
                world(home), requester: Self.owner, ink: Self.ink, json: false, authenticate: OwnerProbe(allow: false).check)
            #expect(out.exitCode == EX_NOPERM)
            #expect(store(home).readGuardConfig()?.judgeMode == .live)
        }
    }

    @Test func offWhenOff_asksNothing() async throws {
        try await withHome { home in
            let probe = OwnerProbe(allow: true)
            let out = await AutoRun.off(world(home), requester: .unattended, ink: Self.ink, json: false, authenticate: probe.check)
            #expect(out.exitCode == 0)
            #expect(probe.summaries.isEmpty)
            #expect(out.stdout == "○ Auto is off. rv's rules decide alone.\n")
        }
    }

    // MARK: Probe

    @Test func probeReadsTheJudgesAnswer() {
        let view = MatchingView("git remote -v")
        func deny(_ rule: JudgeRule, _ reason: String) -> EvaluationResult {
            EvaluationResult(outcome: .deny(Deny(ruleID: rule.ruleID, reason: reason), matched: nil), matchingView: view)
        }
        #expect(AutoProbe.read(EvaluationResult(outcome: .plain, matchingView: view)) == .answered(stopped: false))
        #expect(AutoProbe.read(deny(.block, "Laya judge: block (risk 0.97)")) == .answered(stopped: true))
        #expect(AutoProbe.read(deny(.review, "Laya judge: review (risk 0.61)")) == .answered(stopped: true))
        let loading = "Laya judge is still loading on this device; retry in a few seconds."
        #expect(AutoProbe.read(deny(.review, loading)) == .judgeNotAnswering(loading))
        #expect(AutoRun.judgeWhy(loading) == "the model is still loading")
        // On the lean stop list the call ran; rvd's would-be names the judge's `not-read`.
        let notRead = "Laya judge did not read this command (the judge is still loading); rv let it run and logged it."
        let ran = EvaluationResult(
            outcome: .deny(Deny(ruleID: JudgeRule.notReadRuleID, reason: notRead), matched: nil), matchingView: view)
        #expect(AutoProbe.read(ran) == .judgeNotAnswering(notRead))
        #expect(AutoRun.judgeWhy(notRead) == "the model is still loading")
        #expect(AutoRun.isJudgeStop(DecisionRecord(
            time: Self.t0, verdict: .allowed, host: .hook(.claude), tool: .bash,
            wouldBe: DecisionWouldBe(verdict: .denied, rule: JudgeRule.notReadRuleID.rawValue, lean: true))) == false)
        // A model that can't load starts like a score and has none.
        let broken = "Laya judge: compiled model not verified (weights changed); run rv doctor."
        #expect(AutoProbe.read(deny(.review, broken)) == .judgeNotAnswering(broken))
        let rule = EvaluationResult(
            outcome: .deny(Deny(ruleID: RuleID(rawValue: "core.git:reset-hard")!, reason: "no"), matched: nil), matchingView: view)
        #expect(AutoProbe.read(rule) == .judgeNotAsked(AutoProbe.stoppedByRule))
        let undecided = EvaluationResult(outcome: .indeterminate(.budgetExhausted), matchingView: view)
        #expect(AutoProbe.read(undecided) == .judgeNotAsked(AutoProbe.undecided))
    }

    /// A rule that decides first is not the judge being slow: one ask.
    @Test func aRuleThatStopsTheCheckIsAskedOnce() async {
        let asked = Mutex(0)
        let reading = await AutoProbe.run(ask: {
            asked.withLock { $0 += 1 }
            return EvaluationResult(outcome: .indeterminate(.budgetExhausted), matchingView: MatchingView(AutoProbe.command))
        })
        #expect(reading == .judgeNotAsked(AutoProbe.undecided))
        #expect(asked.withLock { $0 } == 1)
    }

    /// rvd answers the caller it can't identify, as it does over XPC on a Mac:
    /// the ask must be one such a caller may make.
    private final class RuntimeTransport: ServiceTransport {
        let runtime: ServiceRuntime
        let consults = Mutex(0)
        init(_ runtime: ServiceRuntime) { self.runtime = runtime }
        func hello(clientSemver: String) async throws -> HelloAckView { throw ServiceTransportError.timeout }
        func send(_ body: Data) async throws -> Data {
            try IPCJSON.encode(await runtime.dispatch(IPCJSON.decode(IPCRequest.self, from: body)))
        }
        func sendHookConsult(_ body: Data, timeoutMs: Int) async throws -> Data {
            consults.withLock { $0 += 1 }
            return try await send(body)
        }
        func invalidate() {}
    }

    @Test func theProbeIsAnsweredByAnRvdThatCannotIdentifyTheCaller() async throws {
        let home = try isolatedHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        let runtime = ServiceRuntime(home: home, allowOnceDirectory: try isolatedAllowOnceDirectory())
        let transport = RuntimeTransport(runtime)
        let client = try isolatedClient(transport: transport)
        let answer = await client.peekThroughRvd(
            command: ShellCommand(rawValue: AutoProbe.command), home: home, timeoutMs: 8_000)
        #expect(answer?.decision == .allow)
        #expect(transport.consults.withLock { $0 } == 1, "the rvd hooks use, identified as hooks do")
        // `evaluate` stays closed to that caller.
        let refused = await runtime.dispatch(IPCRequest(method: .evaluate(EvaluateParams(
            request: GatedEvaluate.makeRequest(command: ShellCommand(rawValue: AutoProbe.command), home: home)))))
        if case .evaluate = refused.result { Issue.record("evaluate must stay refused") }
    }

    /// Under observe rvd lets the check run; the probe reads what guarding
    /// would do, so a judge that isn't answering can't pass for one that is.
    @Test func theProbeReadsTheWouldBeVerdict() async throws {
        let home = try isolatedHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        let config = RVPolicyPaths.configDirectory(home: home)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try Data(#"{"guard": {"mode": "observe"}}"#.utf8).write(to: config.appendingPathComponent("config.json"))
        let runtime = ServiceRuntime(home: home, allowOnceDirectory: try isolatedAllowOnceDirectory())
        let client = try isolatedClient(transport: RuntimeTransport(runtime))
        let answer = await client.peekThroughRvd(
            command: ShellCommand(rawValue: "git reset --hard"), home: home, timeoutMs: 8_000)
        guard case .deny? = answer?.decision else {
            Issue.record("expected the would-be deny, got \(String(describing: answer))")
            return
        }
    }

    // MARK: Bare rv

    @Test func bareRV_showsAnAutoRow() {
        let inputs = StatusInputs(
            version: "0.4.0", service: .running, agents: [.claude: .enforce], events: [],
            secrets: 0, consoleConnected: false, auto: .on(stoppedToday: 3))
        let lines = StatusRenderer().render(StatusViewModel(inputs, now: Self.t0, calendar: .current), palette: colorOffPalette)
        #expect(lines.contains("  Auto        on  ·  3 stopped today   rv auto"))
        let none = StatusInputs(
            version: "0.4.0", service: .running, agents: [.claude: .enforce], events: [],
            secrets: 0, consoleConnected: false)
        let plain = StatusRenderer().render(StatusViewModel(none, now: Self.t0, calendar: .current), palette: colorOffPalette)
        #expect(plain.contains { $0.contains("auto") } == false)
    }

    // MARK: Helpers

    enum Answer: Sendable {
        case allow, judgeBlock, warming, rvdDown
    }

    private func world(
        _ home: URL, supported: Bool = true, model: Bool = true, answer: Answer = .allow
    ) -> AutoRun.World {
        let bundle = home.appendingPathComponent(".config/rv/models/laya-ft-v2-coreml", isDirectory: true)
        let view = MatchingView(AutoProbe.command)
        return AutoRun.World(
            home: homePath(home),
            supported: supported,
            health: { _ in model ? .ok(engine: .ft, bundle: bundle) : .missing(engine: .ft, expected: bundle) },
            fetch: JudgeModelFetch(home: homePath(home), download: { _, _, _ in false }),
            ask: {
                switch answer {
                case .allow:
                    return EvaluationResult(outcome: .plain, matchingView: view)
                case .judgeBlock:
                    return EvaluationResult(outcome: .deny(Deny(
                        ruleID: JudgeRule.block.ruleID, reason: "Laya judge: block (risk 0.97)"), matched: nil), matchingView: view)
                case .warming:
                    return EvaluationResult(outcome: .deny(Deny(
                        ruleID: JudgeRule.review.ruleID, reason: "Laya judge is still loading on this device; retry in a few seconds."),
                        matched: nil), matchingView: view)
                case .rvdDown:
                    return nil
                }
            },
            probeBudget: .milliseconds(10),
            observing: false,
            now: { Self.t0 },
            timeZone: Self.utc)
    }

    private func homePath(_ home: URL) -> HomeDirectory {
        HomeDirectory(rawValue: home.path)!
    }

    private func store(_ home: URL) -> HostModeStore {
        HostModeStore(configDirectory: home.appendingPathComponent(".config/rv", isDirectory: true))
    }

    private func writeConfig(_ home: URL, _ json: String) throws {
        let dir = home.appendingPathComponent(".config/rv", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: dir.appendingPathComponent("config.json"))
    }

    private func withHome(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-auto-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func withHome(_ body: (URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-auto-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await body(root)
    }
}
