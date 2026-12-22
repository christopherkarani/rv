/// Local working-tree / index versus shared remote effect.
package enum GitEffectScope: String, Sendable, Equatable, Codable {
    case localWorkingTree
    case localIndex
    case localWorkingTreeAndIndex
    case localRef
    case remote
}

public enum GitPushForce: String, Sendable, Equatable, Codable {
    case none
    case forceWithLease
    case force
}

public enum GitResetMode: String, Sendable, Equatable, Codable {
    case soft
    case mixed
    case hard
    case merge
    case keep
}

public enum GitRestoreDestination: String, Sendable, Equatable, Codable {
    case worktree
    case index
    case worktreeAndIndex
}

public enum GitStashVerb: String, Sendable, Equatable, Codable {
    case push
    case pop
    case apply
    case drop
    case clear
    case list
    case show
}

public enum GitRebaseVerb: String, Sendable, Equatable, Codable {
    case start
    case abort
    case continueRebase = "continue"
    case skip
}

/// Typed Git operation. Flags, refs, remotes, and pathspecs live on the case.
public enum GitAction: Sendable, Equatable, Codable {
    case createBranch(name: String, startPoint: String?, force: Bool)
    case switchBranch(name: String, force: Bool)
    case discardWorktree(pathspecs: [String], source: String?)
    case restore(pathspecs: [String], destination: GitRestoreDestination, source: String?)
    case reset(mode: GitResetMode, target: String?)
    case clean(force: Bool, dryRun: Bool, directories: Bool)
    case push(remote: String?, refspec: String?, force: GitPushForce)
    /// Push verb recognized but argv unparsed (unknown flags, extra
    /// positionals, dynamic tokens, trailing words). Fails closed as a
    /// remote mutation: there is no allow arm for an unproven push.
    /// Dry-run is never unparsed (preview sends nothing).
    case pushUnparsed(args: [String])
    case deleteRemoteRef(remote: String?, refspec: String?)
    case deleteBranch(name: String, force: Bool)
    case deleteTag(name: String, remote: String?)
    case stash(verb: GitStashVerb)
    case rebase(verb: GitRebaseVerb, onto: String?)

    package var effectScope: GitEffectScope {
        switch self {
        case .createBranch, .switchBranch, .deleteBranch, .stash, .rebase:
            return .localRef
        case .discardWorktree, .clean:
            return .localWorkingTree
        case .restore(_, let destination, _):
            switch destination {
            case .worktree, .worktreeAndIndex:
                return .localWorkingTree
            case .index:
                return .localIndex
            }
        case .reset(let mode, _):
            switch mode {
            case .hard, .merge:
                return .localWorkingTreeAndIndex
            case .keep, .mixed, .soft:
                return .localIndex
            }
        case .push, .pushUnparsed, .deleteRemoteRef, .deleteTag:
            return .remote
        }
    }

    public var effects: ActionEffects {
        ActionEffects(kinds: effectKinds)
    }

    public var resources: ResourceScope {
        switch self {
        case .createBranch(let name, _, _), .switchBranch(let name, _):
            return .git(remote: nil, ref: .branch(BranchName(name)))
        case .push(let remote, let refspec, _), .deleteRemoteRef(let remote, let refspec):
            // A push payload is always a refspec, even when it spells a plain
            // branch name — it is never observable as BranchName. A push with
            // neither remote nor refspec is the empty scope, as before T2.
            if remote == nil, refspec == nil {
                return .none
            }
            return .git(
                remote: remote.map(RemoteName.init(rawValue:)),
                ref: refspec.map { .refspec($0) }
            )
        case .pushUnparsed:
            // Unparsed push: unknown target, no scope. Fails closed as a
            // remote mutation through effects (see effectKinds); never allow.
            return .none
        case .deleteBranch(let name, _):
            return .git(remote: nil, ref: .branch(BranchName(name)))
        case .deleteTag(let name, let remote):
            return .git(
                remote: remote.map(RemoteName.init(rawValue:)),
                ref: .tag(TagName(name))
            )
        case .discardWorktree, .restore, .reset, .clean, .stash, .rebase:
            return .none
        }
    }

    public var explainAction: String {
        switch self {
        case .createBranch(_, _, false):
            return "branch creation"
        case .createBranch(_, _, true):
            return "force branch create/reset"
        case .switchBranch:
            return "branch switch"
        case .discardWorktree:
            return "working-tree overwrite/discard"
        case .restore(_, .worktree, _), .restore(_, .worktreeAndIndex, _):
            return "working-tree overwrite/discard"
        case .restore(_, .index, _):
            return "index unstage"
        case .reset(let mode, _):
            switch mode {
            case .hard: return "reset --hard"
            case .merge: return "reset --merge"
            case .keep: return "reset --keep"
            case .soft: return "reset --soft"
            case .mixed: return "reset --mixed"
            }
        case .clean(_, true, _):
            return "clean dry-run"
        case .clean(true, false, _):
            return "clean force"
        case .clean:
            return "clean"
        case .push(_, _, .force):
            return "force-push"
        case .push(_, _, .forceWithLease):
            return "force-push with lease"
        case .push, .pushUnparsed:
            return "push"
        case .deleteRemoteRef:
            return "remote ref delete"
        case .deleteBranch(_, true):
            return "force branch delete"
        case .deleteBranch:
            return "branch delete"
        case .deleteTag:
            return "tag delete"
        case .stash(let verb):
            return "stash \(verb.rawValue)"
        case .rebase(.abort, _):
            return "rebase abort"
        case .rebase(.continueRebase, _):
            return "rebase continue"
        case .rebase(.skip, _):
            return "rebase skip"
        case .rebase:
            return "rebase"
        }
    }

    public var explainScope: String {
        switch effectScope {
        case .localWorkingTree:
            return "local working tree"
        case .localIndex:
            return "local index"
        case .localWorkingTreeAndIndex:
            return "local working tree and index"
        case .localRef:
            return "local"
        case .remote:
            return "remote"
        }
    }

    public var explainEffect: String? {
        if effectKinds.contains(.workingTreeDiscard) {
            return "working-tree discard"
        }
        if effectKinds.contains(.remoteSharedBranchMutation) {
            return "remote shared-branch mutation"
        }
        if effectKinds.contains(.localBranchCreate) {
            return "local branch create"
        }
        return nil
    }

    public var explainRemote: String? {
        resources.gitRemote?.rawValue
    }

    public var explainRef: String? {
        switch self {
        case .createBranch(let name, _, _), .switchBranch(let name, _),
            .deleteBranch(let name, _), .deleteTag(let name, _):
            return name
        case .push(_, let refspec, _), .deleteRemoteRef(_, let refspec):
            return refspec
        case .reset(_, let target):
            return target
        case .rebase(_, let onto):
            return onto
        case .discardWorktree, .restore, .clean, .stash, .pushUnparsed:
            return nil
        }
    }

    public var explainPathspec: String? {
        switch self {
        case .discardWorktree(let pathspecs, _), .restore(let pathspecs, _, _):
            return pathspecs.isEmpty ? nil : pathspecs.joined(separator: " ")
        default:
            return nil
        }
    }

    public func proposedAction(
        command: ShellCommand,
        workingDirectory: WorkingDirectory?
    ) -> ProposedAction {
        .shell(
            ShellAction.analyzed(
                AnalyzedShell(
                    fingerprint: fingerprint,
                    scope: ActionScope(workingDirectory: workingDirectory),
                    supportingCommand: command,
                    analysis: .git(self)
                )
            )
        )
    }

    /// A force push, or a branch delete, that reaches `main` or `master`, or
    /// one whose branch is not known. `currentBranch` is what `HEAD` names.
    public func rewritesSharedBranch(currentBranch: String?) -> Bool {
        let refspec: String?
        switch self {
        case .push(_, let spec, let force):
            guard force != .none || spec?.hasPrefix("+") == true else { return false }
            refspec = spec
        case .deleteRemoteRef(_, let spec):
            refspec = spec
        case .pushUnparsed:
            return true
        case .createBranch, .switchBranch, .discardWorktree, .restore, .reset, .clean, .deleteBranch, .deleteTag,
             .stash, .rebase:
            return false
        }
        guard var branch = refspec?.split(separator: ":").last.map(String.init) ?? currentBranch else { return true }
        if branch.hasPrefix("+") { branch.removeFirst() }
        if branch.hasPrefix("refs/heads/") { branch.removeFirst("refs/heads/".count) }
        if branch == "HEAD" || branch == "@" {
            guard let currentBranch else { return true }
            branch = currentBranch
        }
        return branch.isEmpty || branch.contains(where: { "*$`".contains($0) }) || GitSharedBranch.contains(branch)
    }

    private var effectKinds: [ActionEffectKind] {
        switch self {
        case .createBranch(_, _, false):
            return [.localBranchCreate]
        case .discardWorktree:
            return [.workingTreeDiscard]
        case .restore(_, .worktree, _), .restore(_, .worktreeAndIndex, _):
            return [.workingTreeDiscard]
        case .restore(_, .index, _):
            return []
        case .reset(let mode, _):
            switch mode {
            case .hard, .merge:
                return [.workingTreeDiscard]
            case .soft, .mixed, .keep:
                return []
            }
        case .clean(let force, let dryRun, _):
            return force && dryRun == false ? [.workingTreeDiscard] : []
        case .push(_, _, let force):
            return force != .none ? [.remoteSharedBranchMutation] : [.remoteBranchMutation]
        case .pushUnparsed:
            // Unknown force-ness, unknown target: unconditional human
            // review, never the shared-branch probe (no resources) and
            // never an allow arm.
            return [.remoteBranchMutation]
        case .deleteRemoteRef:
            return [.remoteSharedBranchMutation]
        case .switchBranch(_, true):
            return [.workingTreeDiscard]
        case .createBranch, .switchBranch, .deleteBranch, .deleteTag, .stash, .rebase:
            return []
        }
    }

    private var fingerprint: ActionFingerprint {
        switch self {
        case .createBranch(let name, _, let force):
            return .make("shell:git.create-branch", (force ? [.field("force")] : []) + [.field(name)])
        case .switchBranch(let name, let force):
            return .make("shell:git.switch", (force ? [.field("force")] : []) + [.field(name)])
        case .discardWorktree(let pathspecs, let source):
            return .make("shell:git.discard", [.field(source ?? ""), .list(pathspecs)])
        case .restore(let pathspecs, let destination, _):
            return .make("shell:git.restore", [.field(destination.rawValue), .list(pathspecs)])
        case .reset(let mode, let target):
            return .make("shell:git.reset", [.field(mode.rawValue), .field(target ?? "")])
        case .clean(let force, let dryRun, let directories):
            return .make(
                "shell:git.clean", [.field("\(force)"), .field("\(dryRun)"), .field("\(directories)")])
        case .push(let remote, let refspec, let force):
            return .make(
                "shell:git.push", [.field(force.rawValue), .field(remote ?? ""), .field(refspec ?? "")])
        case .pushUnparsed(let args):
            // The fingerprint must not embed raw argv: unparsed args can
            // carry secrets (credential-bearing URLs), and space-joining
            // collides (["a b"] vs ["a", "b"]). Hash NUL-joined args
            // instead; exec argv cannot contain NUL, so the join is exact.
            return .make(
                "shell:git.push",
                [.field("unparsed"), .field(RVDigest.sha256Hex(Array(args.joined(separator: "\u{0}").utf8)))])
        case .deleteRemoteRef(let remote, let refspec):
            return .make("shell:git.delete-remote-ref", [.field(remote ?? ""), .field(refspec ?? "")])
        case .deleteBranch(let name, let force):
            return .make("shell:git.delete-branch", [.field("\(force)"), .field(name)])
        case .deleteTag(let name, let remote):
            return .make("shell:git.delete-tag", [.field(remote ?? ""), .field(name)])
        case .stash(let verb):
            return .make("shell:git.stash", [.field(verb.rawValue)])
        case .rebase(let verb, let onto):
            return .make("shell:git.rebase", [.field(verb.rawValue), .field(onto ?? "")])
        }
    }
}
