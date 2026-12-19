import RVDomain
import RVHooks

/// Test-local HookEvaluateWorld. Omitted file port returns indeterminate
/// so the file deny is the core-packs indeterminate stop.
func hookWorld(
    evaluate: @escaping @Sendable (ShellCommand, WorkingDirectory?) async -> EvaluationResult,
    evaluateFile: (@Sendable (FileToolAction, WorkingDirectory?) async -> EvaluationResult)? = nil,
    mintOnDeny: (@Sendable (EvaluationResult, WorkingDirectory?) async -> AllowOnceUnlockMint?)? =
        nil,
    recordHostAsk: (@Sendable (HookRequest, ProposedAction) async throws -> Void)? = nil
) -> HookEvaluateWorld {
    let incomplete = EvaluationResult(outcome: .indeterminate(.corePacksUnavailable))
    return HookEvaluateWorld(
        evaluate: evaluate,
        evaluateFile: evaluateFile ?? { _, _ in incomplete },
        mintOnDeny: mintOnDeny ?? { _, _ in nil },
        recordHostAsk: recordHostAsk ?? { _, _ in }
    )
}

/// The plain-voice stop of `git reset --hard`, as the stop card renders
/// it. An ask-tier verdict is the same plain stop (no asks, no codes).
func resetHardAskCard() -> StopCard {
    stopCard(
        command: ShellCommand(rawValue: "git reset --hard"),
        deny: Deny(
            ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
            reason: "git reset --hard destroys uncommitted changes. Use 'git stash' first."),
        voice: .plain)
}

/// What a host's separate `next` field carries for `card`: the person's step.
func cardNext(_ card: StopCard) -> String {
    card.youLine
}
