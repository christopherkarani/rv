import Dispatch
import Foundation
import Synchronization
import Testing
import RVDomain
import RVPolicy
@testable import RVService

/// A judge whose prediction goes through a real admission (bounded by the
/// judge deadline the offload binds) and never answers until released.
///
/// Whether the wait was bounded is read from the run itself: the call came
/// back `late` while the prediction was still stuck (`boundedWhileStuck`).
/// A watchdog, armed when the prediction is asked for, releases it after
/// 30 s so a missing bound fails the test instead of hanging it. The
/// watchdog only breaks a hang; it never decides the verdict, so time a
/// loaded runner spends before the judge, or resuming the test after it,
/// cannot fail a wait the bound did end.
private final class StuckJudge: JudgePort, Sendable {
    private let admission = JudgeAdmission(limit: 4)
    private let release = DispatchSemaphore(value: 0)
    private let delivered = DispatchSemaphore(value: 0)
    private let state = Mutex((released: false, late: false, lateWhileStuck: false))

    /// The judge call returned `late` before anything released the
    /// prediction: the judge bound, not a release, ended the wait.
    var boundedWhileStuck: Bool { state.withLock { $0.lateWhileStuck } }

    func judge(_ call: JudgeCall) -> JudgeRuntime.JudgeRun {
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(30)) { [weak self] in
            self?.free()
        }
        let release = self.release
        let logger = call.onLateResult ?? { _, _ in }
        let run = JudgeRuntime.admitted(
            through: admission,
            onLate: { [delivered] run, ran in
                logger(run, ran)
                delivered.signal()
            }
        ) {
            release.wait()
            return .failed
        }
        if case .late = run {
            state.withLock { state in
                state.late = true
                state.lateWhileStuck = state.released == false
            }
        }
        return run
    }

    /// Releases the prediction and, when it went late, waits for its late
    /// row so nothing writes into a home the test is about to remove.
    func finish() {
        free()
        if state.withLock({ $0.late }) {
            _ = delivered.wait(timeout: .now() + 10)
        }
    }

    private func free() {
        let first = state.withLock { state in
            guard state.released == false else { return false }
            state.released = true
            return true
        }
        if first { release.signal() }
    }
}

private let now = Date(timeIntervalSince1970: 1_800_000_000)
/// Pack-allowed and outside the safe lane, so it reaches the judge.
private let judged = ShellCommand(rawValue: "python3 deploy.py --prod")

/// A guard home with an installed (fake) judge bundle, so the door
/// consults the judge port.
private func homeWithBundle() throws -> HomeDirectory {
    let home = try guardHome(mode: nil)
    let bundle = RVPolicyPaths.configDirectory(home: home)
        .appendingPathComponent("models/\(JudgeRuntime.ftBundleName)", isDirectory: true)
    try FileManager.default.createDirectory(
        at: bundle.appendingPathComponent("model.mlpackage"), withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: bundle.appendingPathComponent("tokenizer.json"))
    return home
}

/// On the lean stop list (the default) a late judge's call runs, and its row
/// says the judge did not read it (Chris, 21 Dec 2026); before, it went to
/// review. `guard.stops: full` keeps review (`JudgeDegradedTests`).
private func expectLateReview(_ result: EvaluationResult, home: HomeDirectory, judge: StuckJudge) throws {
    #expect(judge.boundedWhileStuck, "the judge wait was not bounded")
    #expect(result.decision == .allow, "a late judge's call runs on the lean stop list, got \(result.decision)")
    // The door's own row. The released prediction logs a `lateOf` row of
    // its own, which lands first if the watchdog frees it before the door
    // writes (a starved runner resuming the test late).
    let row = try #require(try judgeLog(home).first { $0["lateOf"] == nil })
    #expect(row["note"] as? String == "not-read; judge-late; context: partial")
    #expect(row["live"] as? String == "allow")
    #expect(row["wouldBeRule"] as? String == "core.judge:not-read")
}

/// rvd's doors without a hook deadline (SDK evaluate, explain, classify,
/// the agent bridge, approval-path peeks) bound the judge, and only the
/// judge: the rule verdict never turns indeterminate because of it, and a
/// stuck prediction answers review within the bound.
@Suite("Judge bound on non-hook doors", .timeLimit(.minutes(3)))
struct JudgeNonHookBoundTests {
    /// Shorter than the production `nonHookBudget`, with seconds of slack
    /// for the evaluation that runs before the judge on a starved runner:
    /// the slot wait ends at `budget - inferenceHeadroom` from the offload.
    static let budget: Duration = .seconds(5)

    /// The judge budget already spent when the evaluation starts: pattern
    /// search keeps its own ceiling, so the rule's deny stands.
    @Test func aSpentJudgeBudgetLeavesTheRuleDeny() async throws {
        let home = try homeWithBundle()
        let judge = StuckJudge()
        defer {
            judge.finish()
            remove(home)
        }
        let door = GatedEvaluate(EvaluateSession(), judge: judge)
        let result = await JudgeOffload.$judgeBudget.withValue(.zero) {
            await door.apply(
                command: ShellCommand(rawValue: "git reset --hard"), cwd: wd("/tmp/ws"), home: home,
                grants: EphemeralAllowOnceTable(), now: now, allowlist: { .empty })
        }
        guard case .deny(let deny) = result.decision else {
            Issue.record("a spent judge budget must leave the reset-hard deny, got \(result.decision)")
            return
        }
        #expect(deny.ruleID.rawValue == "core.git:reset-hard")
    }

    /// A stuck prediction on an evaluate door answers at its judge bound,
    /// as on the hook door (lean: it runs, logged not read).
    @Test func aStuckJudgeOnAnEvaluateDoorReviewsInsideItsBound() async throws {
        let home = try homeWithBundle()
        let judge = StuckJudge()
        defer {
            judge.finish()
            remove(home)
        }
        let door = GatedEvaluate(EvaluateSession(), judge: judge)
        let result = await JudgeOffload.$judgeBudget.withValue(Self.budget) {
            await door.apply(
                command: judged, cwd: wd("/tmp/ws"), home: home,
                grants: EphemeralAllowOnceTable(), now: now, allowlist: { .empty })
        }
        try expectLateReview(result, home: home, judge: judge)
    }

    /// The approval paths (`pendingResolve`, the hook review ceremony) peek
    /// through `LiveCompileSet.livePeek`, which binds the judge bound too.
    @Test func anApprovalPeekBoundsAStuckJudge() async throws {
        let home = try homeWithBundle()
        let judge = StuckJudge()
        defer {
            judge.finish()
            remove(home)
        }
        let compileSet = LiveCompileSet(
            snapshots: nil, catalog: nil, home: home,
            uptimeNanoseconds: { DispatchTime.now().uptimeNanoseconds }, judge: judge)
        let peek = compileSet.livePeek(
            store: nil, grants: EphemeralAllowOnceTable(), judgeBudget: Self.budget)
        let result = await peek(judged, wd("/tmp/ws"), now)
        try expectLateReview(result, home: home, judge: judge)
    }
}
