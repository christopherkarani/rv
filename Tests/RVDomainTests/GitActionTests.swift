import Testing
import RVDomain

@Suite("GitAction")
struct GitActionTests {
    @Test func deleteRemoteRef_isRemoteMutationNotPush() {
        let deleted = GitAction.deleteRemoteRef(remote: "origin", refspec: "topic")
        #expect(deleted.effects.kinds == [.remoteSharedBranchMutation])
        #expect(deleted.effectScope == .remote)
        #expect(deleted.explainAction == "remote ref delete")
        #expect(
            deleted.resources == .git(remote: RemoteName("origin"), ref: .refspec("topic"))
        )
        let proposed = deleted.proposedAction(
            command: ShellCommand(rawValue: "git push origin :topic"),
            workingDirectory: WorkingDirectory(validating: "/tmp/rv")
        )
        #expect(proposed.gitAction == deleted)
    }

    @Test func proposedAction_carriesEffectsNotCommandText() {
        let action = GitAction.createBranch(name: "feature", startPoint: nil, force: false)
        let proposed = action.proposedAction(
            command: ShellCommand(rawValue: "git checkout -- file.swift"),
            workingDirectory: WorkingDirectory(validating: "/tmp/rv")
        )
        #expect(proposed.effects.kinds == [.localBranchCreate])
        #expect(
            proposed.resources == .git(remote: nil, ref: .branch(BranchName("feature")))
        )
        #expect(proposed.supportingCommand?.rawValue == "git checkout -- file.swift")
    }

    @Test func restore_usesClosedDestinationNotBoolFlags() {
        let worktree = GitAction.restore(
            pathspecs: ["file.swift"],
            destination: .worktree,
            source: nil
        )
        let index = GitAction.restore(
            pathspecs: ["file.swift"],
            destination: .index,
            source: nil
        )
        let both = GitAction.restore(
            pathspecs: ["file.swift"],
            destination: .worktreeAndIndex,
            source: nil
        )
        #expect(worktree.effectScope == .localWorkingTree)
        #expect(worktree.effects.kinds == [.workingTreeDiscard])
        #expect(worktree.explainAction == "working-tree overwrite/discard")
        #expect(index.effectScope == .localIndex)
        #expect(index.effects.kinds.isEmpty)
        #expect(index.explainAction == "index unstage")
        #expect(both.effectScope == .localWorkingTree)
        #expect(both.effects.kinds == [.workingTreeDiscard])
        #expect(both.explainAction == "working-tree overwrite/discard")
    }

    @Test func pushUnparsed_fingerprintHidesRawArgsAndSplitsBoundaries() {
        func fingerprint(_ args: [String]) -> String {
            GitAction.pushUnparsed(args: args).proposedAction(
                command: ShellCommand(rawValue: "git push"),
                workingDirectory: WorkingDirectory(validating: "/tmp/rv")
            ).fingerprint.rawValue
        }
        let secret = "https://user:s3cret@example.com/repo.git"
        let hashed = fingerprint(["origin", secret])
        #expect(hashed.hasPrefix("shell:git.push:unparsed:"))
        #expect(hashed.contains("s3cret") == false)
        #expect(hashed.contains(secret) == false)
        // Join-sensitive: ["a b"] and ["a", "b"] must not collide.
        #expect(fingerprint(["a b"]) != fingerprint(["a", "b"]))
        #expect(fingerprint(["a", "b"]) == fingerprint(["a", "b"]))
    }

    @Test func pushUnparsed_hasNoScopeButRemoteMutationEffects() {
        let action = GitAction.pushUnparsed(args: ["origin", "main"])
        #expect(action.resources == .none)
        #expect(action.effects.kinds == [.remoteBranchMutation])
        #expect(action.effectScope == .remote)
    }

    @Test func deleteBranch_isLocalRefWithoutRemoteFlag() {
        let deleted = GitAction.deleteBranch(name: "stale", force: true)
        #expect(deleted.effectScope == .localRef)
        #expect(deleted.explainAction == "force branch delete")
        #expect(deleted.effects.kinds.isEmpty)
        #expect(
            deleted.resources == .git(remote: nil, ref: .branch(BranchName("stale")))
        )
        let soft = GitAction.deleteBranch(name: "topic", force: false)
        #expect(soft.explainAction == "branch delete")
        #expect(soft.effectScope == .localRef)
    }
}
