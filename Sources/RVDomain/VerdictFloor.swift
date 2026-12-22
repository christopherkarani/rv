/// The law every verdict floor obeys, in one place.
///
/// A floor is a step that looks at a finished `EvaluationResult` and may
/// make it stricter: the exhaustion and self-protection floors in
/// `evaluate`, the git, filesystem and unwrap-limit semantics, the
/// packs-only, nested-agent, secrets-scan and observe floors in RVService,
/// the unrecorded-override check in the gate. Each floor computes what it
/// would return and hands both values to `hold`, which keeps the original
/// whenever the proposal would loosen it:
///
/// 1. A stop (deny or indeterminate) never becomes allow.
/// 2. A pinned deny never becomes a deny a human may unlock.
/// 3. An indeterminate, which nobody can unlock, never becomes one either.
///
/// `VerdictFloorLawTests` checks the laws over a set of results of every
/// kind; the `floor-shape` preflight check finds a function that skips
/// `hold`. An override that lifts a deny on purpose (`PolicyGate`) returns
/// a `PolicyDecision`, not a result, and is not a floor.
public enum VerdictFloor {
    public static func hold(_ original: EvaluationResult, _ proposed: EvaluationResult) -> EvaluationResult {
        if original.decision == .allow { return proposed }
        switch proposed.decision {
        case .allow:
            return original
        case .indeterminate:
            return proposed
        case .deny:
            if HookAuthorization.isPinned(proposed) { return proposed }
            if case .indeterminate = original.decision { return original }
            return HookAuthorization.isPinned(original) ? original : proposed
        }
    }
}
