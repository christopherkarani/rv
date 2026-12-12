/// How far a person may take a stop past rv, by the rule that stopped it.
///
/// The stop card (RVHooks) and `rv unlock CODE --always` (RVCLI) both read
/// this, so both say the same thing: a rule that throws away work nobody
/// committed, or rewrites a branch other people share, may be run once
/// (when its stop carries an unlock code) but is never always allowed. A
/// pinned stop carries no code at all; that is the hook door's verdict,
/// not this type's.
public enum StopReach: Sendable, Equatable {
    /// Unlock once, or always allow in this repo.
    case alwaysAllowable
    /// Unlock once at most: running it loses uncommitted work.
    case losesWork
    /// Unlock once at most: it rewrites or pushes to a shared remote branch.
    case rewritesShared

    /// `core.git` rules whose command throws away work git never kept.
    static let workLosingGitRules: Set<String> = [
        "reset-hard", "reset-merge", "checkout-discard", "checkout-ref-discard",
        "restore-worktree", "restore-worktree-explicit", "clean-force", "stash-clear",
    ]

    public init(rule: RuleID) {
        if rule.pack == .coreGit, Self.workLosingGitRules.contains(rule.pattern) {
            self = .losesWork
            return
        }
        if let builtin = BuiltinRule(rule) {
            switch builtin {
            case .workingTreeDiscard:
                self = .losesWork
                return
            case .remoteSharedBranchMutation:
                self = .rewritesShared
                return
            default:
                break
            }
        }
        // Any pack's force push (`core.git:push-force-long`,
        // `strict_git:push-force-any`) or push to a shared branch
        // (`strict_git:push-main`).
        let pattern = rule.pattern
        if pattern.contains("push-force") || pattern.contains("force-push") || pattern.hasPrefix("push-main")
            || pattern.hasPrefix("push-master") || pattern.hasPrefix("push-mirror")
        {
            self = .rewritesShared
            return
        }
        self = .alwaysAllowable
    }

    /// Whether `rv unlock CODE --always` may add an exception for it.
    public var allowsAlways: Bool { self == .alwaysAllowable }
}
