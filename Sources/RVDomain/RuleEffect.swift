/// What running a stopped command does, stated once, as a type. Code that
/// needs to know whether a rule loses work, pushes over a shared branch,
/// or only destroys its own operand asks `RuleEffect.of(_:)`. It never
/// reads that meaning out of a rule's name.
///
/// Bundled pack rules are listed exactly (`bundled`). A rule from any
/// other pack (a custom pack, a future pack) gets `nameGuess`, which only
/// ever adds effects that make rv stricter. It never adds
/// `destroysOperandOnly`, the one effect that relaxes a pin. The
/// RVPacksTests drift test fails when a bundled rule the guess would tag
/// is missing from `bundled`, or `bundled` names a rule that does not exist.
public enum RuleEffect: String, Sendable, Hashable, CaseIterable {
    /// Throws away work git never kept (`reset --hard`, `checkout -- .`,
    /// `clean -f`, `stash clear`). `--always` is refused.
    case losesUncommittedWork
    /// Moves HEAD past changes or deletes untracked files (`reset --hard`,
    /// `reset --merge`, `clean -f`): mid-rebase recovery cannot put it back.
    case discardsHistoryOrUntracked
    /// Force-pushes over a remote branch.
    case forcePush
    /// Pushes to a branch other people share (`main`, `master`, `--mirror`).
    case pushesSharedBranch
    /// Destroys its file operand without reading or copying it anywhere
    /// (`rm`, `unlink`, `shred`, `truncate -s 0`, `find -delete`). A secret operand of such a
    /// rule keeps the pack rule's pinned 0.11.0 id instead of `core.secrets`.
    case destroysOperandOnly
    /// Its operand is what a `find` expression selects, so whether it only
    /// destroys depends on the expression (`-exec`/`-ok` run another
    /// command). Always comes with `destroysOperandOnly`.
    case findSelectsOperand

    /// The effects of `rule`: exact for bundled packs, a stricter-only
    /// guess for any other pack.
    public static func of(_ rule: RuleID) -> Set<RuleEffect> {
        if bundledPacks.contains(rule.pack) { return bundled[rule] ?? [] }
        return nameGuess(rule.pattern)
    }

    /// Every bundled rule that has an effect. A rule absent here has none.
    public static let bundled: [RuleID: Set<RuleEffect>] = {
        var table: [RuleID: Set<RuleEffect>] = [:]
        func add(_ pack: PackID, _ patterns: [String], _ effects: Set<RuleEffect>) {
            for pattern in patterns { table[RuleID(pack: pack, pattern: pattern), default: []].formUnion(effects) }
        }
        add(.coreGit, [
            "reset-hard", "reset-merge", "checkout-discard", "checkout-ref-discard",
            "restore-worktree", "restore-worktree-explicit", "clean-force", "stash-clear",
        ], [.losesUncommittedWork])
        add(.coreGit, ["reset-hard", "reset-merge", "clean-force"], [.discardsHistoryOrUntracked])
        add(.coreGit, ["push-force-long", "push-force-short"], [.forcePush])
        add(.strictGit, ["push-force-any"], [.forcePush])
        add(.strictGit, ["push-mirror", "push-master", "push-main"], [.pushesSharedBranch])
        add(.coreFilesystem, [
            "rm-rf-root-home", "rm-r-f-separate-root-home", "rm-recursive-force-root-home", "rm-rf-general",
            "rm-glob-home", "rm-r-f-separate", "rm-recursive-force-long",
            "unlink-root-home", "unlink-general", "shred-root-home", "shred-general",
            "truncate-zero-root-home", "truncate-zero-general",
        ], [.destroysOperandOnly])
        add(.coreFilesystem, ["find-delete-root-home", "find-delete-general"], [.destroysOperandOnly, .findSelectsOperand])
        return table
    }()

    /// Packs whose rules `bundled` lists exactly. A rule in one of these
    /// packs that `bundled` leaves out has no effect.
    public static let bundledPacks: Set<PackID> = [.coreGit, .strictGit, .coreFilesystem]

    /// The guess for a rule rv does not ship. It keeps the spellings the
    /// name checks used before effects were typed, and adds only effects
    /// that refuse `--always` or keep a rule out of rebase recovery.
    static func nameGuess(_ pattern: String) -> Set<RuleEffect> {
        var effects: Set<RuleEffect> = []
        if ["reset-hard", "reset-merge", "clean-force"].contains(pattern) {
            effects.formUnion([.losesUncommittedWork, .discardsHistoryOrUntracked])
        }
        if pattern.contains("push-force") || pattern.contains("force-push") { effects.insert(.forcePush) }
        if pattern.hasPrefix("push-main") || pattern.hasPrefix("push-master") || pattern.hasPrefix("push-mirror") {
            effects.insert(.pushesSharedBranch)
        }
        return effects
    }
}

extension PackID {
    public static let strictGit = PackID(unchecked: "strict_git")

    /// Whether this pack sits under `namespace` (`database` holds
    /// `database.mysql`, not a pack named `database`).
    public func isIn(namespace: String) -> Bool { rawValue.hasPrefix(namespace + ".") }

    /// rv's own rule namespaces (`rv.*`), which describe rv protecting
    /// itself rather than a habit of the person's.
    public var isRVOwned: Bool { rawValue.hasPrefix("rv.") }
}
