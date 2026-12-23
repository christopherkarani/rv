import Foundation
import Testing
import RVDomain
import RVHistory
import RVPolicy
@testable import RVService

/// A fixed judge reading.
private struct FixedJudge: JudgePort {
    let run: JudgeRuntime.JudgeRun
    func judge(_ call: JudgeCall) -> JudgeRuntime.JudgeRun { run }
}

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let fakeBundle = JudgeSelection(
    engine: .ft, bundle: URL(fileURLWithPath: "/nonexistent/rv-fake-bundle", isDirectory: true), shadow: false
)
/// Pack-allowed and outside the safe lane, so it reaches the judge.
private let judged = ShellCommand(rawValue: "python3 deploy.py --prod")

/// Chris, 21 Dec 2026: on the host's lean stop list a call the judge could
/// not read runs, and its decision-log and judge-log rows say so. A judge
/// that answers, and a pack deny, are unchanged; `guard.stops: full` keeps
/// review.
@Suite("Judge not read on the lean stop list")
struct JudgeNotReadLeanTests {
    static let unread: [JudgeRuntime.JudgeRun] = [
        .failed, .warming, .busy, .late, .circuitOpen(retryIn: .seconds(5)), .unreachable, .refused("bad bundle"),
    ]

    private static func decide(
        _ command: ShellCommand, run: JudgeRuntime.JudgeRun, stops: StopList, home: HomeDirectory
    ) async -> (result: EvaluationResult, call: DecisionCall) {
        let inputs = EvaluationInputs(
            guardMode: .enforce, judge: fakeBundle, store: .gather(home: home, cwd: nil), stops: stops)
        let call = DecisionCall()
        let result = await DecisionCall.$current.withValue(call) {
            await GatedEvaluate(EvaluateSession(), judge: FixedJudge(run: run)).gated(
                .apply, GatedEvaluate.makeRequest(command: command, home: home), cwd: nil, home: home,
                grants: EphemeralAllowOnceTable(), now: now, allowlist: { .empty }, host: .hook(.claude),
                tool: .bash, inputs: inputs)
        }
        return (result, call)
    }

    @Test("lean: a judge that could not read the call lets it run, logged not read", arguments: unread)
    func unreadRunsAndIsLogged(run: JudgeRuntime.JudgeRun) async throws {
        let home = try guardHome(mode: nil)
        defer { remove(home) }
        let decided = await Self.decide(judged, run: run, stops: .lean, home: home)
        #expect(decided.result.decision == .allow, "\(run): \(decided.result.decision)")
        // The decision-log row: it ran, and the judge did not read it.
        let wouldBe = try #require(decided.call.wouldBe)
        #expect(wouldBe.rule == JudgeRule.notReadRuleID.rawValue)
        #expect(wouldBe.rule == "core.judge:not-read")
        #expect(wouldBe.isLeanCut)
        // The judge-log row says the same.
        let row = try #require(try judgeLog(home).last)
        #expect(row["live"] as? String == "allow")
        #expect(row["wouldBeRule"] as? String == "core.judge:not-read")
        #expect((row["note"] as? String)?.hasPrefix("not-read; ") == true)
    }

    @Test("full: a judge that could not read the call still sends it to review", arguments: unread)
    func fullKeepsReview(run: JudgeRuntime.JudgeRun) async throws {
        let home = try guardHome(mode: nil)
        defer { remove(home) }
        let decided = await Self.decide(judged, run: run, stops: .full, home: home)
        guard case .deny(let deny) = decided.result.decision else {
            Issue.record("full must keep review for \(run), got \(decided.result.decision)")
            return
        }
        #expect(deny.ruleID == JudgeRule.review.ruleID)
    }

    @Test("lean: a judge that answers block still stops")
    func aJudgeVerdictStillStops() async throws {
        let home = try guardHome(mode: nil)
        defer { remove(home) }
        let run = JudgeRuntime.JudgeRun.verdict(try effectVerdict(choice: "block", risk: 0.99))
        let decided = await Self.decide(judged, run: run, stops: .lean, home: home)
        guard case .deny(let deny) = decided.result.decision else {
            Issue.record("a judge's own answer must still stop, got \(decided.result.decision)")
            return
        }
        #expect(JudgeRule(deny.ruleID) != nil)
    }

    @Test("lean: a pack deny is never turned into an allow by a judge failure")
    func aPackDenyStands() async throws {
        let home = try guardHome(mode: nil)
        defer { remove(home) }
        let decided = await Self.decide(ShellCommand(rawValue: "git reset --hard"), run: .late, stops: .lean, home: home)
        guard case .deny(let deny) = decided.result.decision else {
            Issue.record("the reset-hard deny must stand, got \(decided.result.decision)")
            return
        }
        #expect(deny.ruleID.rawValue == "core.git:reset-hard")
    }

    @Test func notReadWordsAreNotAJudgeStop() {
        #expect(JudgeRule(JudgeRule.notReadRuleID) == nil)
        #expect(RuleWords.words(rule: JudgeRule.notReadRuleID.rawValue) == "the judge didn't read it")
    }
}
