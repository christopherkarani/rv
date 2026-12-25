import Foundation
import RVDomain
import RVPolicy
import Testing
@testable import RVService
import RVHistory

/// `rv observe on` (`guard.observe` = `all`, Chris 18 Dec 2026): every hook
/// call runs, rv's own files, secret files and commands rv cannot read
/// included, and each stop guarding would make is logged as an observed
/// would-stop under its own rule. A peek (`rv test`, `rv why`) still shows
/// the stop; without the key nothing changes.
@Suite("Observe all: nothing stops, every stop is logged", .timeLimit(.minutes(4)))
struct ObserveAllTests {
    static let now = Date(timeIntervalSince1970: 1_700_000_000)
    static let observeAll = #"{"guard":{"observe":"all"}}"#

    /// Stops guarding makes, across the classes the observe floor keeps
    /// stopped: a pack stop, a catastrophe, rv's own config, a secret
    /// file, rv's admin command and a program rv cannot read.
    static let stops = [
        "git reset --hard",
        "rm -rf ~",
        "cat ~/.ssh/id_rsa",
        "rv host mode claude off",
    ]

    /// Build 29 ("Packs are the stop list"): no longer stops guarding
    /// makes on the host. A read of rv's config (pack fix 1) and a program
    /// rv cannot read (Cut: can't-read verdicts) run and are logged.
    static let formerStops = [
        "cat ~/.config/rv/config.json",
        #"eval "$(echo bGF1bmNoY3RsIGJvb3RvdXQ= | base64 -d)""#,
    ]

    @Test("runs on the host stop list (build 29): guarding and observing both run it", arguments: formerStops)
    func formerStopRuns(command: String) async throws {
        let place = try Place()
        defer { place.remove() }
        let guarding = await place.apply(command, config: "{}")
        #expect(guarding.decision == .allow, "\(command): \(guarding.decision)")
        let observing = await place.apply(command, config: Self.observeAll)
        #expect(observing.decision == .allow, "\(command): \(observing.decision)")
    }

    @Test("every stop guarding makes runs, with an observed row under its rule", arguments: stops)
    func stopRuns(command: String) async throws {
        let place = try Place()
        defer { place.remove() }
        let guarding = await place.apply(command, config: "{}")
        #expect(guarding.decision != .allow, "\(command): guarding must stop it")
        let observing = await place.apply(command, config: Self.observeAll)
        #expect(observing.decision == .allow, "\(command): \(observing.decision)")
        let config = RVPolicyPaths.configDirectory(home: place.home)
        if case .deny(let deny, _) = guarding.outcome {
            let rows = DenialLedger(configDirectory: config).records(asOf: Self.now)
            #expect(rows.contains { $0.observed && $0.ruleID == deny.ruleID }, "\(command): \(rows)")
        } else if case .indeterminate(let reason) = guarding.decision {
            // An indeterminate stop goes to audit.jsonl only.
            let events = AuditLedger(configDirectory: config).events().filter { $0.kind == .commandObserved }
            #expect(events.contains { $0.reason == reason.rawValue && $0.detail["verdict"] == "indeterminate" },
                    "\(command): \(events)")
        } else {
            Issue.record("\(command): no logged stop to look for in \(guarding.outcome)")
        }
    }

    @Test("a peek still shows the stop", arguments: stops)
    func peekShowsStop(command: String) async throws {
        let place = try Place()
        defer { place.remove() }
        place.write(config: Self.observeAll)
        let peeked = await GatedEvaluate().peek(
            command: ShellCommand(rawValue: command), cwd: place.cwd, home: place.home,
            grants: EphemeralAllowOnceTable(), now: Self.now, allowlist: { .empty })
        #expect(peeked.decision != .allow, "\(command)")
    }

    @Test("rv doctor's proof call still stops while observing")
    func proofCallStops() async throws {
        let place = try Place()
        defer { place.remove() }
        let proof = await HookProofGate.$quiet.withValue(true) {
            await place.apply(HookProof.command, config: Self.observeAll)
        }
        #expect(proof.decision != .allow, "\(proof.decision)")
        let plain = await place.apply(HookProof.command, config: Self.observeAll)
        #expect(plain.decision == .allow)
    }

    @Test("an allow stays an allow and writes no row")
    func allowUntouched() async throws {
        let place = try Place()
        defer { place.remove() }
        let observing = await place.apply("ls -la", config: Self.observeAll)
        #expect(observing.decision == .allow)
        #expect(DenialLedger(configDirectory: RVPolicyPaths.configDirectory(home: place.home))
            .records(asOf: Self.now).isEmpty)
    }

    @Test("only exactly guard.observe = all turns it on", arguments: [
        #"{"guard":{"observe":"ALL"}}"#,
        #"{"guard":{"observe":"on"}}"#,
        #"{"guard":{"observe":true}}"#,
        #"{"guard.observe":"all"}"#,
        #"{"guard":{"observe":"all","observe":"all"}}"#,
    ])
    func onlyExactKey(config: String) async throws {
        let place = try Place()
        defer { place.remove() }
        let result = await place.apply("git reset --hard", config: config)
        #expect(result.decision != .allow, "\(config)")
    }

    @Test("an Edit to rv's wiring runs, with an observed row")
    func fileDoorRuns() throws {
        let place = try Place()
        defer { place.remove() }
        let action = FileToolAction(
            kind: .write, path: FileToolPath(rawValue: place.home.rawValue + "/.claude/settings.json"))
        place.write(config: "{}")
        let guarding = GatedEvaluate().runFile(action, home: place.home, host: .hook(.claude), now: Self.now)
        #expect(guarding.decision != .allow)
        place.write(config: Self.observeAll)
        let observing = GatedEvaluate().runFile(action, home: place.home, host: .hook(.claude), now: Self.now)
        #expect(observing.decision == .allow)
        let rows = DenialLedger(configDirectory: RVPolicyPaths.configDirectory(home: place.home))
            .records(asOf: Self.now)
        #expect(rows.contains { $0.observed })
    }

    @Test("a file write outside a hook call still stops")
    func fileDoorTTYStops() throws {
        let place = try Place()
        defer { place.remove() }
        place.write(config: Self.observeAll)
        let action = FileToolAction(
            kind: .write, path: FileToolPath(rawValue: place.home.rawValue + "/.claude/settings.json"))
        #expect(GatedEvaluate().runFile(action, home: place.home, host: .tty, now: Self.now).decision != .allow)
    }

    /// The owner's own rules (`rv rules`, typed rules) stop nothing while
    /// observing either: they are logged under their rule.
    @Test("a stop from the owner's own policy runs, with an observed row")
    func ownPolicyRuns() async throws {
        let place = try Place()
        defer { place.remove() }
        let ruleID = RuleID(pack: .coreGit, pattern: "observe-own-policy")
        try TypedRuleStore(baseDirectory: RVPolicyPaths.configDirectory(home: place.home)).saveMachine([
            TypedRule(
                id: ruleID, predicate: .gitPush(force: .exactly(.forceWithLease), branch: "feature"),
                verdict: .deny, origin: .machine),
        ])
        let command = "git push --force-with-lease origin feature"
        guard case .deny(let deny) = await place.apply(command, config: "{}").decision else {
            Issue.record("guarding: the owner's rule must stop it")
            return
        }
        #expect(deny.ruleID == ruleID)
        #expect(await place.apply(command, config: Self.observeAll).decision == .allow)
        let rows = DenialLedger(configDirectory: RVPolicyPaths.configDirectory(home: place.home)).records(asOf: Self.now)
        #expect(rows.contains { $0.observed && $0.ruleID == ruleID })
    }

    /// The judge deciding (`judge.mode = live`) stops nothing while
    /// observing: its stop (here a judge that cannot answer, which sends
    /// the call to review) runs and is logged.
    @Test("a judge stop runs, with an observed row")
    func judgeStopRuns() async throws {
        let place = try Place()
        defer { place.remove() }
        let bundle = try #require(JudgeRuntime.expectedBundleDir(engine: .ft, home: place.home))
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let judge = ObserveAllStubJudge()
        let command = "python3 deploy.py --prod"
        // `guard.stops: full`: on the lean stop list (the default) a judge
        // that cannot answer lets the call run, logged not read (Chris,
        // 21 Dec 2026; `JudgeNotReadLeanTests`).
        let live = #"{"judge":{"mode":"live","engine":"ft"},"guard":{"stops":"full"}}"#
        let guarding = await place.apply(command, config: live, judge: judge)
        guard case .deny(let deny) = guarding.decision else {
            Issue.record("guarding: a judge that cannot answer must not allow, got \(guarding.decision)")
            return
        }
        #expect(deny.ruleID.pack == .coreJudge)
        let judgeLog = RVPolicyPaths.configDirectory(home: place.home).appendingPathComponent("judge-log.jsonl")
        func logLines() -> [String] {
            ((try? String(contentsOf: judgeLog, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        let before = logLines().count
        let observing = await place.apply(
            command, config: #"{"judge":{"mode":"live","engine":"ft"},"guard":{"observe":"all","stops":"full"}}"#, judge: judge)
        #expect(observing.decision == .allow)
        let rows = DenialLedger(configDirectory: RVPolicyPaths.configDirectory(home: place.home)).records(asOf: Self.now)
        #expect(rows.contains { $0.observed && $0.ruleID == deny.ruleID })
        // The judge log says what happened: it ran, the judge's stop a would-be.
        #expect(logLines().count > before, "the judge logs the observed call")
        for line in logLines().dropFirst(before) {
            #expect(line.contains(#""live":"allow""#), "\(line)")
            #expect(line.contains(#""guard":"observe""#), "\(line)")
        }
    }

    /// rvd reads the switch the way the hook does: a file others could
    /// have written, or one Swift's strict reader refuses, is not on.
    @Test("rvd ignores a config others can write, a symlink, or loose JSON")
    func rvdUsesTheHooksChecks() async throws {
        let place = try Place()
        defer { place.remove() }
        let file = RVPolicyPaths.configDirectory(home: place.home).appendingPathComponent("config.json")
        place.write(config: Self.observeAll)
        #expect(ObserveAllSwitch.isOn(home: place.home))
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: file.path)
        #expect(await place.run("git reset --hard").decision != .allow)
        try FileManager.default.removeItem(at: file)
        let elsewhere = file.deletingLastPathComponent().appendingPathComponent("real.json")
        try Self.observeAll.write(to: elsewhere, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: elsewhere)
        #expect(ObserveAllSwitch.isOn(home: place.home) == false)
        #expect(await place.run("git reset --hard").decision != .allow)
        try FileManager.default.removeItem(at: file)
        #expect(await place.apply("git reset --hard", config: #"{"a":1,"a":1,"guard":{"observe":"all"}}"#)
            .decision != .allow)
    }

    @Test("observing, rvd's hook budget ends every copy before the hook stops waiting")
    func hookBudgetShortensOnlyWhileObserving() throws {
        let place = try Place()
        defer { place.remove() }
        place.write(config: "{}")
        #expect(ObserveAll.hookBudget(HookDeadline.budget, home: place.home) == HookDeadline.budget)
        place.write(config: Self.observeAll)
        let budget = ObserveAll.hookBudget(HookDeadline.budget, home: place.home)
        #expect(budget == .milliseconds(4_500))
        // UndoHookPoint gives a copy the budget less its reply margin.
        #expect(budget - UndoHookPoint.replyMargin <= .milliseconds(2_000))
        #expect(ObserveAll.hookBudget(HookDeadline.budget, home: nil) == HookDeadline.budget)
    }

    @Test("GuardConfig reads exactly guard.observe = all, and its date")
    func configParse() {
        let on = GuardConfig(jsonData: Data(#"{"guard":{"observe":"all","observe_since":"2026-12-18T18:40:00Z"}}"#.utf8))
        #expect(on.observesAll)
        #expect(on.observeSince == Date(timeIntervalSince1970: 1_797_619_200))
        #expect(GuardConfig(jsonData: Data(#"{"guard":{"observe":"All"}}"#.utf8)).observesAll == false)
        #expect(GuardConfig(jsonData: Data(#"{"guard":{"mode":"observe"}}"#.utf8)).observesAll == false)
        // A host-observe posture is untouched by the new key.
        #expect(on.machineMode == .enforce)
    }

    struct Place {
        let home: HomeDirectory
        let cwd: WorkingDirectory

        init() throws {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("rv-observe-all-\(UUID().uuidString)", isDirectory: true)
            let repo = url.appendingPathComponent("CodingProjects/app", isDirectory: true)
            try FileManager.default.createDirectory(
                at: repo.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
            home = try #require(HomeDirectory(validating: url.path))
            cwd = try #require(WorkingDirectory(validating: repo.path))
            try FileManager.default.createDirectory(
                at: RVPolicyPaths.configDirectory(home: home), withIntermediateDirectories: true)
        }

        func write(config: String) {
            let file = RVPolicyPaths.configDirectory(home: home).appendingPathComponent("config.json")
            try? config.write(to: file, atomically: true, encoding: .utf8)
        }

        func apply(_ command: String, config: String, judge: (any JudgePort)? = nil) async -> EvaluationResult {
            write(config: config)
            let evaluate = judge.map { GatedEvaluate(EvaluateSession(), judge: $0) } ?? GatedEvaluate()
            return await evaluate.apply(
                command: ShellCommand(rawValue: command), cwd: cwd, home: home,
                grants: EphemeralAllowOnceTable(), now: ObserveAllTests.now,
                allowlist: { .empty }, host: .hook(.claude))
        }

        /// `apply` with the config file left as it is.
        func run(_ command: String) async -> EvaluationResult {
            await GatedEvaluate().apply(
                command: ShellCommand(rawValue: command), cwd: cwd, home: home,
                grants: EphemeralAllowOnceTable(), now: ObserveAllTests.now,
                allowlist: { .empty }, host: .hook(.claude))
        }

        func remove() { try? FileManager.default.removeItem(atPath: home.rawValue) }
    }
}

/// A judge that cannot answer (its circuit is open).
private final class ObserveAllStubJudge: JudgePort, Sendable {
    func judge(_ call: JudgeCall) -> JudgeRuntime.JudgeRun { .circuitOpen(retryIn: .seconds(30)) }
}
