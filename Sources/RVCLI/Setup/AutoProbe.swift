import Foundation
import RVDomain
import RVPolicy
import RVIPC
import RVService

/// `rv auto on`'s proof that the judge answers: one harmless command rvd is
/// asked to explain, until the judge scores it or the time is up. `explain`
/// runs the same rules and judge as a hook call but only peeks: it logs no
/// decision, spends no grant, and any caller may ask it (rvd refuses
/// `evaluate` over XPC). Never in process: the point is rvd's judge, which
/// is what agents meet.
enum AutoProbe {
    /// Pack-allowed and outside the safe lane (`SafeCommandLane`), so the
    /// judge scores it rather than waving it through.
    static let command = "git remote -v"
    /// How long `rv auto on` waits for a cold model (rvd waits 5 s per call
    /// for a load in progress: `JudgeRuntime.daemonLoadWait`).
    static let budget: Duration = .seconds(20)
    static let callTimeoutMs = 8_000
    static let retryDelay: Duration = .milliseconds(400)

    enum Reading: Equatable, Sendable {
        /// The judge scored it. `stopped`: it would stop this harmless
        /// command (a false stop, shown as such).
        case answered(stopped: Bool)
        /// rvd answered for the judge: it is loading, busy or unreachable.
        case judgeNotAnswering(String)
        /// Something else decided the command before the judge saw it (a
        /// rule of the owner's, or rv could not finish the check). Asking
        /// again gives the same answer.
        case judgeNotAsked(String)
        /// rvd itself did not answer.
        case rvdDown
    }

    /// How rvd's answer reads. A `core.judge` stop whose reason is not a
    /// score is the judge failing closed (`JudgeRuntime.failClosed`); on the
    /// lean stop list the call ran instead, its would-be the judge's
    /// `not-read` rule.
    static func read(_ result: EvaluationResult) -> Reading {
        switch result.decision {
        case .allow:
            return .answered(stopped: false)
        case .deny(let deny):
            if deny.ruleID == JudgeRule.notReadRuleID { return .judgeNotAnswering(deny.reason) }
            guard JudgeRule(deny.ruleID) != nil else { return .judgeNotAsked(stoppedByRule) }
            return isScore(deny.reason) ? .answered(stopped: true) : .judgeNotAnswering(deny.reason)
        case .indeterminate:
            return .judgeNotAsked(undecided)
        }
    }

    static let stoppedByRule = "a rule of yours stops \(command)"
    static let undecided = "rv couldn't finish checking \(command)"

    /// `JudgeRuntime.raise`'s reason for a scored verdict, `Laya judge:
    /// block (risk 0.97)`. A model that could not load starts the same way
    /// and has no score.
    static func isScore(_ reason: String) -> Bool {
        reason.hasPrefix("Laya judge: ") && reason.contains(" (risk ") && reason.hasSuffix(")")
    }

    /// Asks rvd until the judge answers or `budget` runs out. `ask` is one
    /// evaluation through rvd (nil when rvd did not answer).
    static func run(
        ask: @Sendable () async -> EvaluationResult?,
        budget: Duration = AutoProbe.budget,
        clock: ContinuousClock = ContinuousClock()
    ) async -> Reading {
        let deadline = clock.now + budget
        var last = Reading.rvdDown
        repeat {
            guard let result = await ask() else { return .rvdDown }
            last = read(result)
            switch last {
            case .answered, .judgeNotAsked, .rvdDown: return last
            case .judgeNotAnswering: break
            }
            try? await Task.sleep(for: retryDelay)
        } while clock.now < deadline
        return last
    }

    /// The live ask: the rvd hooks use, never in process.
    static func live(home: HomeDirectory?) -> @Sendable () async -> EvaluationResult? {
        { await ServiceClient.probing(home: home).peekThroughRvd(
            command: ShellCommand(rawValue: command), home: home, timeoutMs: callTimeoutMs) }
    }
}

extension ServiceClient {
    /// What rvd would answer for `command` when it guards: `explain` over
    /// the consult session hooks use (rvd's identity checked as hooks check
    /// it), and under observe the verdict guarding would give. Nil when rvd
    /// does not answer. No in-process fallback.
    func peekThroughRvd(command: ShellCommand, home: HomeDirectory?, timeoutMs: Int) async -> EvaluationResult? {
        guard let transport else { return nil }
        do {
            let reply = try await send(
                ExplainCall(params: ExplainParams(
                    request: GatedEvaluate.makeRequest(command: command, home: home))),
                using: transport, timeoutMs: timeoutMs, hookConsult: true)
            return reply.wouldBe ?? reply.result
        } catch {
            return nil
        }
    }
}
