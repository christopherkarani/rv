import Foundation
import RVDomain
import RVPolicy
import RVIPC
import RVService

/// `rv auto on`'s proof that the judge answers: one harmless command sent
/// to rvd, as a hook's would be, until the judge scores it or the time is
/// up. Never in process: the point is rvd's judge, which is what agents
/// meet.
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
        /// rvd itself did not answer.
        case rvdDown
    }

    /// How rvd's answer reads. A `core.judge` review whose reason is not a
    /// score is the judge failing closed (`JudgeRuntime.failClosed`); on the
    /// lean stop list the call ran instead, its would-be the judge's
    /// `not-read` rule.
    static func read(_ result: EvaluationResult) -> Reading {
        switch result.decision {
        case .allow:
            return .answered(stopped: false)
        case .deny(let deny):
            if deny.ruleID == JudgeRule.notReadRuleID { return .judgeNotAnswering(deny.reason) }
            guard let judge = JudgeRule(deny.ruleID) else { return .answered(stopped: true) }
            if judge == .review, deny.reason.hasPrefix(scoredPrefix) == false {
                return .judgeNotAnswering(deny.reason)
            }
            return .answered(stopped: true)
        case .indeterminate:
            return .answered(stopped: true)
        }
    }

    /// `JudgeRuntime.raise`'s reason for a scored verdict.
    static let scoredPrefix = "Laya judge: "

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
            if case .answered = last { return last }
            try? await Task.sleep(for: retryDelay)
        } while clock.now < deadline
        return last
    }

    /// The live ask: rvd over the CLI's own transport, never in process.
    static func live(home: HomeDirectory?) -> @Sendable () async -> EvaluationResult? {
        { await ServiceClient(home: home).evaluateThroughRvd(
            command: ShellCommand(rawValue: command), home: home, timeoutMs: callTimeoutMs) }
    }
}

extension ServiceClient {
    /// One evaluation through rvd only, nil when rvd does not answer or
    /// cannot prove it speaks this protocol. No in-process fallback. Where
    /// the call ran but guarding would have done otherwise (a judge that did
    /// not read it, on the lean stop list), that would-be.
    func evaluateThroughRvd(command: ShellCommand, home: HomeDirectory?, timeoutMs: Int) async -> EvaluationResult? {
        guard let transport else { return nil }
        do {
            let reply = try await send(
                EvaluateCall(params: EvaluateParams(
                    request: GatedEvaluate.makeRequest(command: command, home: home),
                    cwd: nil, clientSemver: ProtocolVersion.serviceSemver)),
                using: transport, timeoutMs: timeoutMs)
            let route = EvaluationRoute.path(for: .reply(
                clientSemver: ProtocolVersion.serviceSemver, advertisedServiceSemver: reply.serviceSemver))
            guard case .service = route else { return nil }
            return reply.wouldBe ?? reply.result
        } catch {
            return nil
        }
    }
}
