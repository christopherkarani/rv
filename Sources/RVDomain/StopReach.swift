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

/// Why `rv unlock CODE --always` saves no exception for a stop. Every case
/// changes nothing: the person gets one line, and the once-unlock (when the
/// stop has one) still works.
public enum AlwaysAllowRefusal: String, Sendable, Equatable, Codable, CaseIterable {
    /// Running it throws away work nobody committed.
    case losesWork
    /// It force-pushes, or changes a branch other people share.
    case rewritesShared
    /// It reads or writes a secret, or a path rv protects (its own files).
    case protected
    /// rv could not read all of what it runs (`curl … | sh`), or the check
    /// did not finish.
    case unreadable
    /// A pinned rule: no human transport may allow it.
    case pinned
    /// rv does not stop this command now: there is nothing to always allow.
    case notStopped
    /// The stop was not in a git repository, so there is no "this repo".
    case noRepo
    /// rvd could not write the exception (or record the approval).
    case notSaved

    /// Whether the once-unlock is still worth naming.
    public var onceStillWorks: Bool {
        switch self {
        case .losesWork, .rewritesShared, .noRepo, .notSaved: true
        case .protected, .unreadable, .pinned, .notStopped: false
        }
    }

    /// The one line the person reads, after the `✕`, naming the once way
    /// in only where it still works.
    public func line(code: String) -> String {
        let unlock = "\(CommandVocabulary.Alias.unlock.invocation) \(code)"
        let words: String
        switch self {
        case .losesWork: words = "No always for this one: it loses work."
        case .rewritesShared: words = "No always for this one: it rewrites a branch other people share."
        case .protected: words = "No always for this one: it touches secrets or rv's own files."
        case .unreadable: words = "No always for this one: rv can't read all of what it runs."
        case .pinned: words = "No always for this one: rv never unlocks it."
        case .notStopped: words = "No always needed: rv doesn't stop this command now."
        case .noRepo: words = "No always here: the stop wasn't in a git repo."
        case .notSaved: return "rv couldn't save the exception; nothing changed. Try again, or once: \(unlock)"
        }
        return onceStillWorks ? "\(words) Once: \(unlock)" : words
    }

    /// The refusal for an evaluated stop, or nil when `--always` may save
    /// an exception for it. Shares `StopReach` with the stop card, so the
    /// card offers `--always` exactly where this returns nil for a rule
    /// stop that carries a code. Fails closed: anything but a plain,
    /// unpinned rule deny is refused.
    public static func refusal(for result: EvaluationResult) -> AlwaysAllowRefusal? {
        switch result.decision {
        case .allow: return .notStopped
        case .indeterminate: return .unreadable
        case .deny(let deny):
            if result.analysis.innermost == .unwrapLimited || deny.ruleID == BuiltinRule.unwrapLimited.ruleID {
                return .unreadable
            }
            if deny.ruleID.pack == .coreSecrets || deny.ruleID == BuiltinRule.protectedPathMutation.ruleID {
                return .protected
            }
            if let scope = result.analysis.filesystemAction?.primaryTarget?.scope, case .protectedPath = scope {
                return .protected
            }
            if let refused = refusal(for: deny.ruleID) { return refused }
            if HookAuthorization.isPinned(result) { return .pinned }
            return nil
        }
    }

    /// The rule-level half (`StopReach`), for a stop whose result is gone
    /// (the pending row keeps only its rule id).
    public static func refusal(for rule: RuleID) -> AlwaysAllowRefusal? {
        let reach = StopReach(rule: rule)
        guard reach.allowsAlways == false else { return nil }
        return reach == .losesWork ? .losesWork : .rewritesShared
    }
}
