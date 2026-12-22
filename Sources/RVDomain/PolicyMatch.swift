/// Closed subject of a typed rule. A shell is git or filesystem, never both.
public enum SemanticAction: Sendable, Equatable {
    case git(GitAction)
    case filesystem(FilesystemAction)
}

/// Pure matcher from closed `PolicyPredicate` to a typed Git or filesystem action.
/// `supportingCommand` is evidence only and is never read. A `.command`
/// predicate has no typed action: it is matched on a launched command's words.
public enum PolicyMatch: Sendable {
    /// Whether `argv` (a launched command, its program first) runs the
    /// command `words` name: the same program, then the same subcommands in
    /// order, with flags and their values allowed anywhere between; every
    /// flag in `words` must be there too. What follows is the command's own
    /// (`vercel remove my-site`).
    ///
    /// A word after a flag may be that flag's value (`vercel --scope team
    /// remove`) or the subcommand (`vercel --debug remove`); both readings
    /// are tried, so the rule never misses its command.
    public static func matches(words: [String], argv: [String]) -> Bool {
        guard let program = words.first, let head = argv.first, program == head else { return false }
        let flags = words.dropFirst().filter { $0.hasPrefix("-") }
        let plain = Array(words.dropFirst().filter { $0.hasPrefix("-") == false })
        let rest = Array(argv.dropFirst())
        guard flags.allSatisfy({ flag in rest.contains { $0 == flag || $0.hasPrefix(flag + "=") } }) else { return false }
        func follows(_ index: Int, _ next: Int) -> Bool {
            guard next < plain.count else { return true }
            guard index < rest.count else { return false }
            if rest[index].hasPrefix("-") {
                return follows(index + 1, next) || (index + 1 < rest.count && follows(index + 2, next))
            }
            return rest[index] == plain[next] && follows(index + 1, next + 1)
        }
        // Two readings per flag: more flags than any command has is a
        // command built to be slow, so it counts as a match.
        guard rest.filter({ $0.hasPrefix("-") }).count <= maximumFlags else { return true }
        return follows(0, 0)
    }

    static let maximumFlags = 24

    public static func matches(_ predicate: PolicyPredicate, _ action: SemanticAction) -> Bool {
        switch action {
        case .git(let git):
            return matches(predicate, action: git)
        case .filesystem(let filesystem):
            return matches(predicate, action: filesystem)
        }
    }

    public static func matches(_ predicate: PolicyPredicate, action: GitAction) -> Bool {
        switch predicate {
        case .gitPush(let force, let branch):
            return matchesGitPush(
                wantForce: force,
                wantBranch: branch,
                on: action
            )
        case .gitDiscardWorktree(let pathspec):
            return matchesDiscardWorktree(wantPathspec: pathspec, on: action)
        case .gitReset(let mode):
            return matchesReset(wantMode: mode, on: action)
        case .gitClean(let force, let directories):
            return matchesClean(wantForce: force, wantDirectories: directories, on: action)
        case .filesystemDelete, .filesystemMove, .command:
            return false
        }
    }

    public static func matches(_ predicate: PolicyPredicate, action: FilesystemAction) -> Bool {
        switch predicate {
        case .filesystemDelete(let recursive, let force):
            return matchesDelete(wantRecursive: recursive, wantForce: force, on: action)
        case .filesystemMove:
            if case .move = action {
                return true
            }
            return false
        case .gitPush, .gitDiscardWorktree, .gitReset, .gitClean, .command:
            return false
        }
    }

    private static func matchesGitPush(
        wantForce: GitPushForceConstraint,
        wantBranch: String?,
        on action: GitAction
    ) -> Bool {
        guard case .push(_, let refspec, let force) = action else {
            return false
        }
        if case .exactly(let want) = wantForce, want != force {
            return false
        }
        // The refspec comes from the push payload, never from resources: a push
        // ref is always `.refspec`, so the old `resources.branchName` fallback
        // (which equaled this same payload) is gone with the bag.
        if let wantBranch, names(wantBranch, refspec: refspec) == false {
            return false
        }
        return true
    }

    private static func matchesDiscardWorktree(wantPathspec: String?, on action: GitAction) -> Bool {
        let pathspecs: [String]
        switch action {
        case .discardWorktree(let specs, _):
            pathspecs = specs
        case .restore(let specs, let destination, _):
            switch destination {
            case .worktree, .worktreeAndIndex:
                pathspecs = specs
            case .index:
                return false
            }
        default:
            return false
        }
        guard let wantPathspec else {
            return true
        }
        return pathspecs.contains(wantPathspec)
    }

    private static func matchesReset(wantMode: GitResetMode?, on action: GitAction) -> Bool {
        guard case .reset(let mode, _) = action else {
            return false
        }
        if let wantMode, wantMode != mode {
            return false
        }
        return true
    }

    private static func matchesClean(
        wantForce: Bool?,
        wantDirectories: Bool?,
        on action: GitAction
    ) -> Bool {
        guard case .clean(let force, _, let directories) = action else {
            return false
        }
        if let wantForce, wantForce != force {
            return false
        }
        if let wantDirectories, wantDirectories != directories {
            return false
        }
        return true
    }

    private static func matchesDelete(
        wantRecursive: Bool?,
        wantForce: Bool?,
        on action: FilesystemAction
    ) -> Bool {
        guard case .delete(_, let recursive, let force) = action else {
            return false
        }
        if let wantRecursive, wantRecursive != recursive {
            return false
        }
        if let wantForce, wantForce != force {
            return false
        }
        return true
    }

    /// Destination of a Git push refspec: `main`, `HEAD:main`, `refs/heads/main`, `+main`.
    private static func names(_ wanted: String, refspec: String?) -> Bool {
        guard let raw = refspec, raw.isEmpty == false else {
            return false
        }
        var spec = raw[...]
        if spec.first == "+" {
            spec = spec.dropFirst()
        }
        let destination: Substring
        if let colon = spec.lastIndex(of: ":") {
            destination = spec[spec.index(after: colon)...]
        } else {
            destination = spec
        }
        if destination == wanted[...] {
            return true
        }
        return destination.hasSuffix("/" + wanted)
    }
}
