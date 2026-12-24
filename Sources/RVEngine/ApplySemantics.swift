import RVDomain

/// Compose an already-analyzed unwrap with Git / filesystem semantic policy.
///
/// Pack deny / indeterminate is a floor. Limit / unreliable unwrap never
/// becomes an auto-allow. Product callers go through `evaluateWithSemantics`
/// rather than re-analyzing here.
public func applySemantics(
    pack: EvaluationResult,
    analysis: SemanticAnalysis,
    command: ShellCommand,
    gitWorld: GitAnalysisWorld = .unprobed,
    filesystemWorld: FilesystemAnalysisWorld = .unprobed,
    enabledPacks: [PackID] = dayOnePackIDs,
    policy: EffectiveActionPolicy = .empty
) -> EvaluationResult {
    VerdictFloor.hold(
        pack,
        proposedSemantics(
            pack: pack, analysis: analysis, command: command, gitWorld: gitWorld,
            filesystemWorld: filesystemWorld, enabledPacks: enabledPacks, policy: policy))
}

private func proposedSemantics(
    pack: EvaluationResult,
    analysis: SemanticAnalysis,
    command: ShellCommand,
    gitWorld: GitAnalysisWorld,
    filesystemWorld: FilesystemAnalysisWorld,
    enabledPacks: [PackID],
    policy: EffectiveActionPolicy
) -> EvaluationResult {
    if let floored = pack.packFloor(attaching: analysis) {
        return floored
    }
    let limited = applyUnwrapLimit(pack: pack, analysis: analysis)
    let afterGit = applyGitSemantics(
        pack: limited,
        analysis: analysis,
        command: command,
        context: gitWorld,
        enabledPacks: enabledPacks,
        policy: policy
    )
    let afterFilesystem = applyFilesystemSemantics(
        pack: afterGit,
        analysis: analysis,
        command: command,
        filesystemWorld: filesystemWorld,
        enabledPacks: enabledPacks,
        policy: policy
    )
    // A write that may land on rv's own wiring, over any other verdict but
    // the one that says so for the path itself: a caller may cut the others
    // (the lean stop list lets a write outside the project run).
    if let deny = wiringDeny(over: afterFilesystem, command: command, world: filesystemWorld, analysis: analysis) {
        return deny
    }
    // Host MCP config writes the filesystem parser cannot see
    // (`mcpHostConfigUnmodeledWrite`), only while the guard is on.
    guard case .allow = afterFilesystem.decision, case .probed(let context) = filesystemWorld,
          let guarded = context.mcpHostConfigGuard,
          mcpHostConfigUnmodeledWrite(command.rawValue, guard: guarded, context: context)
    else { return afterFilesystem }
    return mcpHostConfigDeny(pack: afterFilesystem, analysis: analysis)
}

/// `WiringWrites` as a verdict. A program rv can't read counts by the names
/// in its text.
private func wiringDeny(
    over result: EvaluationResult, command: ShellCommand, world: FilesystemAnalysisWorld, analysis: SemanticAnalysis
) -> EvaluationResult? {
    if case .deny(let deny) = result.decision, BuiltinRule(deny.ruleID) == .protectedPathMutation { return nil }
    let context = if case .probed(let probed) = world { probed } else { FilesystemAnalysisContext.empty }
    let isUnread = if case .unwrapLimited = analysis.innermost { true } else { false }
    guard WiringWrites.mayHappen(by: command, in: context)
        || (isUnread && WiringWrites.areNamed(in: command, context))
    else { return nil }
    return EvaluationResult(
        outcome: .deny(Deny(ruleID: RVWiringPaths.ruleID, reason: RVWiringPaths.reason), matched: nil),
        matchingView: result.matchingView,
        analysis: analysis)
}

extension EvaluationResult {
    /// Pack deny / indeterminate is a floor: semantic stages attach `analysis`
    /// but never rewrite the outcome. `nil` means the pack allowed and
    /// semantic policy may tighten.
    func packFloor(attaching analysis: SemanticAnalysis) -> EvaluationResult? {
        switch decision {
        case .deny, .indeterminate:
            var result = self
            result.analysis = analysis
            return result
        case .allow:
            return nil
        }
    }
}

/// Fail-closed deny when unwrap hit a depth / size / parse limit.
public func applyUnwrapLimit(
    pack: EvaluationResult,
    analysis: SemanticAnalysis
) -> EvaluationResult {
    VerdictFloor.hold(pack, proposedUnwrapLimit(pack: pack, analysis: analysis))
}

private func proposedUnwrapLimit(
    pack: EvaluationResult,
    analysis: SemanticAnalysis
) -> EvaluationResult {
    if let floored = pack.packFloor(attaching: analysis) {
        return floored
    }
    var result = pack
    result.analysis = analysis
    guard case .unwrapLimited = analysis.innermost else {
        return result
    }
    return EvaluationResult(
        outcome: .deny(ActionPolicyEngine.Builtin.unwrapLimited, matched: nil),
        matchingView: pack.matchingView,
        analysis: analysis
    )
}
