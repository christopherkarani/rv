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

/// The plain-voice ask stop of `git reset --hard` with no code minted, as
/// the launch stop card renders it: on macOS a recorded ask names the RV
/// app, elsewhere the owner runs it in their own terminal.
func resetHardAskCard(recorded: Bool = true) -> StopCard {
    stopCard(
        command: ShellCommand(rawValue: "git reset --hard"),
        deny: Deny(
            ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
            reason: "git reset --hard destroys uncommitted changes. Use 'git stash' first."),
        kind: .ask(recorded: recorded), unlock: nil, voice: .plain)
}

/// What a host's separate `next` field carries for `card`: the person's step.
func cardNext(_ card: StopCard) -> String {
    card.youLines.joined(separator: "; ")
}

/// The `who` line of a stop text, without its label: what a host's
/// separate `next` field carries.
func stopWho(_ text: String) -> String? {
    text.split(separator: "\n").last.flatMap { line in
        line.hasPrefix("who     ") ? String(line.dropFirst("who     ".count)) : nil
    }
}
