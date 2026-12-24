import RVDomain
import RVEngine
import RVPolicy

/// The stop for a shell an agent opens to type into (`WaitingShell`), on an
/// agent that can (`HookHost.typesIntoPrograms`): rv would never be asked
/// about what it types there.
enum WaitingShellStop {
    static let deny = Deny(
        ruleID: BuiltinRule.waitingShell.ruleID,
        reason: "This opens a shell that waits for commands, and rv is never asked about what is typed into it."
    )

    /// `result`, or the stop. A deny or an unfinished evaluation is kept:
    /// it already stops.
    static func tighten(_ result: EvaluationResult, request: EvaluationRequest) -> EvaluationResult {
        guard request.agentTypesIntoPrograms, case .allow = result.decision,
              WaitingShell.isOpened(by: request.command)
        else { return result }
        return VerdictFloor.hold(result, EvaluationResult(
            outcome: .deny(deny, matched: nil),
            matchingView: result.matchingView,
            analysis: result.analysis,
            boundReview: .mandatoryHuman(deny)
        ))
    }
}
