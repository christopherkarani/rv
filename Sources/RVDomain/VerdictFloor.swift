/// The law every verdict floor obeys, in one place.
///
/// A floor is a step that looks at a finished `EvaluationResult` and may
/// make it stricter: the exhaustion and self-protection floors in
/// `evaluate`, the packs-only, nested-agent, secrets-scan and observe
/// floors in RVService, the unrecorded-override check in the gate. Each
/// floor computes what it would return and hands both values to `hold`,
/// which keeps the original whenever the proposal would loosen it:
///
/// 1. A stop (deny or indeterminate) never becomes allow.
/// 2. A pinned deny never becomes a deny a human may unlock.
///
/// `VerdictFloorLawTests` checks both laws over generated results, so a
/// floor that tries to loosen is caught in tests and still fails closed
/// in production.
public enum VerdictFloor {
    public static func hold(_ original: EvaluationResult, _ proposed: EvaluationResult) -> EvaluationResult {
        if original.decision != .allow, proposed.decision == .allow { return original }
        if case .deny = original.decision, HookAuthorization.isPinned(original),
            case .deny = proposed.decision, HookAuthorization.isPinned(proposed) == false
        {
            return original
        }
        return proposed
    }
}
