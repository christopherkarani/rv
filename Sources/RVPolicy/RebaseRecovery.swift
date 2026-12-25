import RVDomain

/// Pure eligibility for auto-allowing rebase-documented git discards.
public enum RebaseRecovery: Sendable {
    /// `maskedSegments` and `invocationPrefix` are what the matching view
    /// leaves out of the command (`Normalize`); nil when the caller has none
    /// to give.
    public static func isEligible(
        result: EvaluationResult, maskedSegments: [String]? = nil, invocationPrefix: [String]? = nil
    ) -> Bool {
        guard case .deny(let deny) = result.decision else {
            return false
        }
        if isWorktreeDiscardRule(deny.ruleID) == false || isNeverEligibleRule(deny.ruleID) {
            return false
        }
        guard invocationPrefix?.isEmpty ?? true,
            isOneGitDiscard(result.matchingView.rawValue, maskedSegments: maskedSegments ?? [])
        else {
            return false
        }
        if isUnoverridableHardStop(result) {
            return false
        }
        guard let action = result.analysis.gitAction else {
            return false
        }
        return isEligibleGitAction(action)
    }

    /// Rebase recovery may lift the working-tree-discard pin. Secrets,
    /// protected-path, unwrap-limited, and other hard stops stay denied via
    /// `HookAuthorization` pin.
    private static func isUnoverridableHardStop(_ result: EvaluationResult) -> Bool {
        if case .deny(let deny) = result.decision,
           BuiltinRule(deny.ruleID) == .workingTreeDiscard
        {
            return false
        }
        return HookAuthorization.isPinned(result)
    }

    /// The stop for throwing away changes git never saved. Any other stop
    /// on the same command is about something else it does.
    private static func isWorktreeDiscardRule(_ ruleID: RuleID) -> Bool {
        if BuiltinRule(ruleID) == .workingTreeDiscard { return true }
        return ruleID.pack == .coreGit && RuleEffect.of(ruleID).contains(.losesUncommittedWork)
    }

    /// The whole command is one `git checkout` or `git restore`, alone or as
    /// what `bash -c` runs. rv keeps a copy of the git work only, so nothing
    /// else may run or be written along with it. The view drops the quotes
    /// but keeps their text, so an operator inside them refuses too.
    private static func isOneGitDiscard(_ view: String, maskedSegments: [String]) -> Bool {
        guard maskedSegments.isEmpty else { return false }
        let shell = ["bash -c ", "sh -c ", "zsh -c "].first { view.hasPrefix($0) }
        return isPlainGitDiscard(String(view.dropFirst(shell?.count ?? 0)))
    }

    /// Plain words only: any character the shell could read as a redirect,
    /// a substitution, a second command, an escape or a comment refuses.
    private static func isPlainGitDiscard(_ text: String) -> Bool {
        guard text.hasPrefix("git checkout ") || text.hasPrefix("git restore ") else { return false }
        return text.allSatisfy { $0.isLetter || $0.isNumber || " ./_-+@%,:=~^*?[]".contains($0) }
    }

    /// The host MCP config guard is never lifted: restoring `.mcp.json`
    /// mid-rebase is still a write of a host MCP config.
    private static func isNeverEligibleRule(_ ruleID: RuleID) -> Bool {
        if ruleID == MCPHostConfigPaths.ruleID { return true }
        let effects = RuleEffect.of(ruleID)
        return effects.contains(.discardsHistoryOrUntracked) || effects.contains(.forcePush)
    }

    private static func isEligibleGitAction(_ action: GitAction) -> Bool {
        switch action {
        case .discardWorktree:
            return true
        case .restore(_, .worktree, _), .restore(_, .worktreeAndIndex, _):
            return true
        case .reset, .clean, .push, .pushUnparsed, .deleteRemoteRef, .switchBranch, .stash,
            .createBranch, .deleteBranch, .deleteTag, .rebase,
            .restore(_, .index, _):
            return false
        }
    }
}
