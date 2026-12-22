import RVDomain
import RVEngine

/// A judge that could not read a call. Chris, 21 Dec 2026: on the host's
/// lean stop list (`guard.stops: lean`, the default) such a call runs, and
/// its log rows say the judge did not read it. `guard.stops: full` keeps
/// sending it to review (`failClosed`).
///
/// Only a pack-allow ever reaches the judge (`apply`), so no pack or engine
/// deny becomes an allow here. A judge that answers is unchanged: its
/// block and review still stop.
extension JudgeRuntime {
    /// What a call the judge could not read gets.
    enum Unread: Sendable, Equatable {
        /// Review (`failClosed`): `guard.stops: full`.
        case review
        /// It runs, logged under `JudgeRule.notReadRuleID`: the lean stop list.
        case runs
    }

    /// The log note a run-unread call carries ahead of the judge's own
    /// (`judge-late`, `judge-busy`, ...).
    static let notReadNote = "not-read"

    /// Whether `run` is a judge that could not read the call. `unavailable`
    /// is not: no judge is installed there (packs-only, `packsOnlyFloor`).
    static func isUnread(_ run: JudgeRun) -> Bool {
        switch run {
        case .failed, .warming, .busy, .late, .circuitOpen, .unreachable, .refused: true
        case .verdict, .unavailable: false
        }
    }

    /// The would-be a call the judge did not read runs under: a deny of
    /// `JudgeRule.notReadRuleID`, which the lean route lets run and logs.
    static func notRead(_ result: EvaluationResult, run: JudgeRun) -> EvaluationResult {
        let deny = Deny(
            ruleID: JudgeRule.notReadRuleID,
            reason: "Laya judge did not read this command (\(unreadWhy(run))); rv let it run and logged it.")
        return VerdictFloor.hold(result, EvaluationResult(
            outcome: .deny(deny, matched: nil), matchingView: result.matchingView, analysis: result.analysis))
    }

    /// Whether `result` is a call the judge did not read (`notRead`).
    static func isNotRead(_ result: EvaluationResult) -> Bool {
        guard case .deny(let deny) = result.decision else { return false }
        return deny.ruleID == JudgeRule.notReadRuleID
    }

    /// The judge-log note for a run-unread call: `not-read; judge-late`.
    static func notReadLogNote(_ judgeNote: String?) -> String {
        [notReadNote, judgeNote].compactMap(\.self).joined(separator: "; ")
    }

    /// Why, in a few words. `rv auto` reads these (`AutoRun.judgeWhy`).
    private static func unreadWhy(_ run: JudgeRun) -> String {
        switch run {
        case .warming: "the judge is still loading"
        case .busy: "the judge queue is full"
        case .late: "the judge answered too late"
        case .circuitOpen(let retryIn): "the judge is paused after failures, retrying in \(retrySeconds(retryIn))s"
        case .unreachable: "the judge service (dev.rv.judge) is not reachable"
        case .refused(let why): "the judge refused: \(why)"
        case .failed, .unavailable, .verdict: "the judge failed to answer"
        }
    }
}
