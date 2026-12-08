import RVDomain

/// The launch stop list (`guard.stops: lean`, the default): the denies
/// enforce lets run and logs as would-stop, because every other safety
/// tool lets them run and stopping them cost rv more installs than it
/// saved work. Everything not named here stops as before.
///
/// Cut, each only when nothing else in the command stops:
/// - a plain `git push` (no force, no `+refspec`, no delete);
/// - a shell write outside the repository that deletes nothing (`cp`,
///   `mkdir`, `> /tmp/x`), also when there is no repository to measure
///   against (an agent started in `~`); protected paths have their own
///   rule and stop;
/// - cleanup inside the repository (`rm -rf ./build`, `unlink`, `truncate`,
///   `shred`, `dd of=`, `tar --remove-files`) when every target is resolved,
///   inside the repository, below the working directory's repository root
///   and not `.git`; rv keeps a copy first (`UndoHookPoint`, `.watched`);
/// - the disk-admin rules that do not wipe a device (`umount -f`,
///   `losetup`, `btrfs balance`, LVM resizes, `dmsetup create`, ...).
///
/// Kept, on every agent: discarding work, force pushes, `stash clear`,
/// deletes outside the project or of `/`, `~` and `.git`, disk wipes
/// (`ObserveCatastrophe.diskRules`), secrets, rv's own files, and anything
/// rv cannot read.
enum LeanStops {
    /// In-repository cleanup rules: each is cut only when its targets are.
    static let inRepoCleanupRules: Set<RuleID> = Set([
        "rm-rf-general", "rm-r-f-separate", "rm-recursive-force-long", "find-delete-general",
        "unlink-general", "truncate-zero-general", "shred-general", "tar-remove-files-general",
        "dd-overwrite-general",
    ].map { RuleID(pack: .coreFilesystem, pattern: $0) })

    /// Whether `result` alone is on the cut list. `cwd` bounds in-repo
    /// cleanup: a target at or above it is never cut.
    static func isCut(_ result: EvaluationResult, cwd: WorkingDirectory?) -> Bool {
        guard case .deny(let deny) = result.decision else { return false }
        if result.analysis.innermost == .unwrapLimited { return false }
        if deny.ruleID.pack == .systemDisk {
            return ObserveCatastrophe.diskRules.contains(deny.ruleID) == false
        }
        if inRepoCleanupRules.contains(deny.ruleID) {
            guard let action = result.analysis.filesystemAction else { return false }
            return cleansInsideRepository(action, cwd: cwd)
        }
        switch BuiltinRule(deny.ruleID) {
        case .remoteBranchMutation?:
            guard case .push(_, let refspec, .none)? = result.analysis.gitAction else { return false }
            return refspec.map { $0.hasPrefix("+") || $0.contains(":+") } != true
        case .outOfRepoWrite?:
            guard let action = result.analysis.filesystemAction else { return false }
            return writesWithoutDeleting(action)
        case .unresolvedPath?:
            // No repository to measure against (an agent started in `~` or
            // a fresh folder): a write that deletes nothing, to a path rv
            // can spell, is the out-of-repo write above.
            guard let action = result.analysis.filesystemAction else { return false }
            return writesWithoutDeleting(action) && action.targets.allSatisfy(isSpelledOut)
        default:
            return false
        }
    }

    /// Whether lean lets `result` run: it is cut, and every command it is
    /// made of (each chained segment, launched command and shell payload,
    /// read on its own by `segmentVerdict`) allows or is cut too, so a cut
    /// first segment never hides a stop behind it
    /// (`rm -rf build && git reset --hard`). The observe floor (rv's own
    /// protection, catastrophes, programs rv cannot see) is the caller's.
    ///
    /// A compound command has no whole-command analysis (`.unknown`): its
    /// rule must be one lean can cut, and its segments decide, at least one
    /// of them a cut stop.
    static func demotes(
        _ result: EvaluationResult, command: ShellCommand, cwd: WorkingDirectory?,
        segmentVerdict: ((ShellCommand) -> EvaluationResult)?
    ) -> Bool {
        guard case .deny(let deny) = result.decision, isCuttableRule(deny.ruleID) else { return false }
        if result.analysis != .unknown, isCut(result, cwd: cwd) == false { return false }
        guard let segmentVerdict else { return false }
        let segments = ObserveFloor.catastropheSegments(command, inTime: { true }) ?? []
        // A `cd` moves every later segment away from the folder it is read
        // in, so a segment's in-repo cleanup cut means nothing; only the
        // whole command's own write rule (which follows the `cd`) can
        // carry the cut (`mkdir -p ~/x && cd ~/x && echo hi > README.md`).
        let movesDirectory = segments.contains(where: changesDirectory)
        var cutSegment = isCut(result, cwd: cwd)
            || (movesDirectory && result.analysis == .unknown && isWriteRule(deny.ruleID))
        for segment in segments {
            let read = segmentVerdict(ShellCommand(rawValue: segment))
            switch read.decision {
            case .allow:
                continue
            case .indeterminate:
                return false
            case .deny(let segmentDeny):
                guard isCut(read, cwd: cwd) else { return false }
                if movesDirectory, inRepoCleanupRules.contains(segmentDeny.ruleID) { return false }
                cutSegment = true
            }
        }
        return cutSegment
    }

    private static func isWriteRule(_ ruleID: RuleID) -> Bool {
        BuiltinRule(ruleID) == .outOfRepoWrite || BuiltinRule(ruleID) == .unresolvedPath
    }

    private static let directoryVerbs: Set<Substring> = ["cd", "pushd", "popd"]

    private static func changesDirectory(_ segment: String) -> Bool {
        let first = segment.split(whereSeparator: { $0 == " " || $0 == "\t" }).first
        return first.map { directoryVerbs.contains($0) } ?? false
    }

    /// A target rv can name for sure: an absolute path from no variable,
    /// substitution or glob, resolved at least lexically.
    private static func isSpelledOut(_ target: FilesystemTarget) -> Bool {
        target.resolution != .uncertain && target.canonical.hasPrefix("/")
            && target.apparent.contains(where: { "$`*?[".contains($0) }) == false
    }

    /// The rule alone is one lean can cut (its targets still decide).
    private static func isCuttableRule(_ ruleID: RuleID) -> Bool {
        if ruleID.pack == .systemDisk { return ObserveCatastrophe.diskRules.contains(ruleID) == false }
        if inRepoCleanupRules.contains(ruleID) { return true }
        return BuiltinRule(ruleID) == .remoteBranchMutation || isWriteRule(ruleID)
    }

    /// A create, overwrite, mode change or move: nothing is thrown away
    /// outside the repository. A delete there stops.
    private static func writesWithoutDeleting(_ action: FilesystemAction) -> Bool {
        switch action {
        case .delete, .read:
            return false
        case .create, .overwrite, .chmod, .move:
            return action.targets.allSatisfy { $0.protectedMatch == nil && isGitPath($0) == false }
        }
    }

    /// Every target is resolved, inside the repository, strictly below the
    /// working directory and not `.git` or inside it.
    private static func cleansInsideRepository(_ action: FilesystemAction, cwd: WorkingDirectory?) -> Bool {
        guard let cwd else { return false }
        let targets = action.targets
        guard targets.isEmpty == false else { return false }
        let base = cwd.rawValue.hasSuffix("/") ? String(cwd.rawValue.dropLast()) : cwd.rawValue
        return targets.allSatisfy { target in
            guard target.scope == .insideRepository, target.protectedMatch == nil,
                  target.resolution != .uncertain, isGitPath(target) == false
            else { return false }
            let path = LexicalPath.normalized(target.canonical)
            return path.hasPrefix(base + "/") && path.count > base.count + 1
        }
    }

    private static func isGitPath(_ target: FilesystemTarget) -> Bool {
        [target.canonical, target.apparent].contains { path in
            path.split(separator: "/").contains { $0.lowercased() == ".git" }
        }
    }
}

/// `/a/./b/../c/` → `/a/c`, lexically.
enum LexicalPath {
    static func normalized(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": if parts.isEmpty == false { parts.removeLast() }
            default: parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }
}
