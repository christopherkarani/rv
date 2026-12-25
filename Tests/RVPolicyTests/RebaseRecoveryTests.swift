import Foundation
import Testing
import RVDomain
@testable import RVPolicy

struct RebaseRecoveryTests {
    @Test func discardWorktreeIsEligible() {
        #expect(RebaseRecovery.isEligible(result: checkoutDiscardDeny()))
    }

    @Test func restoreWorktreeIsEligible() {
        let result = deny(
            pack: .coreGit,
            pattern: "restore-worktree",
            analysis: .git(.restore(pathspecs: ["."], destination: .worktree, source: nil))
        )
        #expect(RebaseRecovery.isEligible(result: result))
    }

    @Test func restoreStagedOnlyIsNotEligible() {
        let result = deny(
            pack: .coreGit,
            pattern: "restore-staged",
            analysis: .git(.restore(pathspecs: ["."], destination: .index, source: nil))
        )
        #expect(RebaseRecovery.isEligible(result: result) == false)
    }

    @Test func mcpHostConfigDenyIsNeverEligible() {
        let deny = Deny(ruleID: MCPHostConfigPaths.ruleID, reason: MCPHostConfigPaths.reason)
        for analysis: SemanticAnalysis in [
            .git(.discardWorktree(pathspecs: [".mcp.json"], source: nil)),
            .git(.restore(pathspecs: [".mcp.json"], destination: .worktree, source: nil)),
        ] {
            let result = EvaluationResult(
                outcome: .deny(deny, matched: nil), matchingView: "git checkout -- .mcp.json", analysis: analysis)
            #expect(RebaseRecovery.isEligible(result: result) == false)
        }
    }

    @Test func resetHardIsNeverEligible() {
        let result = deny(
            pack: .coreGit,
            pattern: "reset-hard",
            analysis: .git(.reset(mode: .hard, target: nil))
        )
        #expect(RebaseRecovery.isEligible(result: result) == false)
    }

    @Test func builtinWorkingTreeDiscardWithoutGitActionIsNotEligible() {
        let result = EvaluationResult(
            outcome: .deny(ActionPolicyEngine.Builtin.workingTreeDiscard, matched: nil),
            matchingView: "git checkout -- file",
            analysis: .unknown
        )
        #expect(RebaseRecovery.isEligible(result: result) == false)
    }

    @Test func builtinWorkingTreeDiscardWithDiscardWorktreeIsEligible() {
        let result = EvaluationResult(
            outcome: .deny(ActionPolicyEngine.Builtin.workingTreeDiscard, matched: nil),
            matchingView: "git checkout -- file",
            analysis: .git(.discardWorktree(pathspecs: ["file"], source: nil))
        )
        #expect(RebaseRecovery.isEligible(result: result))
    }

    @Test func packRuleWithoutGitActionIsNotEligible() {
        for pattern in ["checkout-discard", "checkout-ref-discard", "restore-worktree", "restore-worktree-explicit"] {
            let result = deny(pack: .coreGit, pattern: pattern, analysis: .unknown)
            #expect(RebaseRecovery.isEligible(result: result) == false, Comment(rawValue: pattern))
        }
    }

    @Test func unwrapLimitedIsNeverEligibleEvenWithCheckoutDiscardRule() {
        let result = EvaluationResult(
            outcome: .deny(
                Deny(ruleID: RuleID(pack: .coreGit, pattern: "checkout-discard"), reason: "checkout"),
                matched: nil
            ),
            matchingView: "bash -c git checkout -- file",
            analysis: .unwrapLimited.wrapping([.bash])
        )
        #expect(RebaseRecovery.isEligible(result: result) == false)
    }

    @Test func secretsDenyIsNeverEligibleEvenWithDiscardWorktree() {
        let result = EvaluationResult(
            outcome: .deny(
                Deny(ruleID: RuleID(pack: .coreSecrets, pattern: "ssh-private-key"), reason: "secret"),
                matched: nil
            ),
            matchingView: "git checkout -- id_rsa",
            analysis: .git(.discardWorktree(pathspecs: ["id_rsa"], source: nil))
        )
        #expect(RebaseRecovery.isEligible(result: result) == false)
    }

    @Test func protectedPathDenyIsNeverEligible() {
        let target = FilesystemTarget(
            apparent: ".ssh/id_rsa",
            canonical: "/isolated-home/.ssh/id_rsa",
            scope: .protectedPath(SecretPathMatch(pattern: "id-rsa", category: .ssh)),
            kind: .unknown,
            resolution: .resolved
        )
        let result = EvaluationResult(
            outcome: .deny(ActionPolicyEngine.Builtin.protectedPath, matched: nil),
            matchingView: "rm -f .ssh/id_rsa",
            analysis: .filesystem(.delete(targets: [target], recursive: false, force: true))
        )
        #expect(RebaseRecovery.isEligible(result: result) == false)
    }

    @Test func otherPackCheckoutDiscardPatternIsNotEligible() {
        let result = deny(
            pack: .systemDisk,
            pattern: "checkout-discard",
            analysis: .git(.discardWorktree(pathspecs: ["file"], source: nil))
        )
        #expect(RebaseRecovery.isEligible(result: result) == false)
    }

    private static let lines: [(view: String, masked: [String], prefix: [String], isEligible: Bool)] = [
        ("git checkout -- file", [], [], true), ("git restore .", [], [], true),
        ("git checkout --theirs -- src/*.swift", [], [], true), ("git checkout HEAD~1 -- caf\u{E9}.txt", [], [], true),
        ("bash -c git checkout -- file", [], [], true),
        ("git checkout -- file > ~/.zshrc", [], [], false), ("git restore . 2>x", [], [], false),
        ("git checkout -- file < x", [], [], false), ("git checkout -- $(x)", [], [], false),
        ("git checkout -- `x`", [], [], false), ("git checkout -- file; x", [], [], false),
        ("git checkout -- file | x", [], [], false), ("git checkout -- file & x", [], [], false),
        ("git checkout -- file\nx", [], [], false), ("git checkout -- {a,b}", [], [], false),
        ("git -C /other checkout -- file", [], [], false), ("git -c core.hooksPath=x checkout -- file", [], [], false),
        ("git checkout -- file", [">x"], [], false), ("git checkout -- file", [], ["GIT_DIR=/other/.git"], false),
        ("bash -c git checkout -- file > x", [], [], false), ("bash -c x; git checkout -- file", [], [], false),
        ("bash -c  ", ["git checkout -- file"], [], false),
    ]

    /// The copy rv keeps is of the git work: anything else on the line stays
    /// a stop, also when only the hidden part of the command shows it.
    @Test(arguments: lines)
    func onlyThePlainGitCommandIsEligible(_ view: String, _ masked: [String], _ prefix: [String], _ isEligible: Bool) {
        let result = EvaluationResult(
            outcome: .deny(Deny(ruleID: RuleID(pack: .coreGit, pattern: "checkout-discard"), reason: "x"), matched: nil),
            matchingView: MatchingView(view), analysis: .git(.discardWorktree(pathspecs: ["file"], source: nil)))
        #expect(
            RebaseRecovery.isEligible(result: result, maskedSegments: masked, invocationPrefix: prefix) == isEligible)
        let gated = PolicyGate.decision(
            for: result, cwd: wd("/tmp/ws"), allowlist: .empty, grant: .none, now: Date(timeIntervalSince1970: 0),
            rebaseInProgress: true, maskedSegments: masked, invocationPrefix: prefix)
        #expect(gated.override == (isEligible ? .rebaseRecovery : .none))
    }

    @Test func unknownAnalysisDoesNotLiftCompoundCommand() {
        let result = deny(
            pack: .coreGit,
            pattern: "checkout-discard",
            analysis: .unknown
        )
        #expect(RebaseRecovery.isEligible(result: result) == false)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let gated = PolicyGate.decision(
            for: result,
            cwd: wd("/tmp/ws"),
            allowlist: .empty,
            grant: .none,
            now: now,
            rebaseInProgress: true
        )
        #expect(gated.override == .none)
        guard case .deny = gated.result.decision else {
            Issue.record("unknown analysis must not rebase-recover")
            return
        }
    }

    @Test func forcePushIsNeverEligible() {
        let result = deny(
            pack: .coreGit,
            pattern: "push-force-long",
            analysis: .git(.push(remote: "origin", refspec: "main", force: .force))
        )
        #expect(RebaseRecovery.isEligible(result: result) == false)
    }

    @Test func deleteRemoteRefIsNeverEligible() {
        let result = deny(
            pack: .coreGit,
            pattern: "push-delete",
            analysis: .git(.deleteRemoteRef(remote: "origin", refspec: "topic"))
        )
        #expect(RebaseRecovery.isEligible(result: result) == false)
    }

    @Test func unoverridableHardStop_usesUnlockableDenyExceptWorkingTreeDiscard() {
        let secrets = EvaluationResult(
            outcome: .deny(
                Deny(ruleID: RuleID(pack: .coreSecrets, pattern: "ssh-private-key"), reason: "secret"),
                matched: nil
            ),
            matchingView: "git checkout -- id_rsa",
            analysis: .git(.discardWorktree(pathspecs: ["id_rsa"], source: nil))
        )
        #expect(UnlockableDeny.isPinned(secrets))
        #expect(RulePinning.blocksAllowOverride(secrets))
        #expect(RebaseRecovery.isEligible(result: secrets) == false)

        let builtinDiscard = EvaluationResult(
            outcome: .deny(ActionPolicyEngine.Builtin.workingTreeDiscard, matched: nil),
            matchingView: "git checkout -- file",
            analysis: .git(.discardWorktree(pathspecs: ["file"], source: nil))
        )
        #expect(UnlockableDeny.isPinned(builtinDiscard))
        #expect(RulePinning.blocksAllowOverride(builtinDiscard))
        #expect(RebaseRecovery.isEligible(result: builtinDiscard))
    }

    @Test func decideAllowsEligibleDiscardBeforeWorkingTreePin() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let denied = EvaluationResult(
            outcome: .deny(ActionPolicyEngine.Builtin.workingTreeDiscard, matched: nil),
            matchingView: "git checkout -- file",
            analysis: .git(.discardWorktree(pathspecs: ["file"], source: nil))
        )
        #expect(RulePinning.blocksAllowOverride(denied))
        let withoutRebase = PolicyGate.decision(
            for: denied,
            cwd: wd("/tmp/ws"),
            allowlist: .empty,
            grant: .pending,
            now: now
        )
        #expect(withoutRebase.override == .none)
        guard case .deny = withoutRebase.result.decision else {
            Issue.record("pin must keep builtin discard denied without rebase")
            return
        }
        let withRebase = PolicyGate.decision(
            for: denied,
            cwd: wd("/tmp/ws"),
            allowlist: .empty,
            grant: .none,
            now: now,
            rebaseInProgress: true
        )
        #expect(withRebase.override == .rebaseRecovery)
        #expect(withRebase.result.decision == .allow)
    }

    @Test func decideKeepsUnwrapLimitedDeniedDuringRebase() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let denied = EvaluationResult(
            outcome: .deny(
                Deny(ruleID: RuleID(pack: .coreGit, pattern: "checkout-discard"), reason: "checkout"),
                matched: nil
            ),
            matchingView: "bash -c git checkout -- file",
            analysis: .unwrapLimited.wrapping([.bash])
        )
        let gated = PolicyGate.decision(
            for: denied,
            cwd: wd("/tmp/ws"),
            allowlist: .empty,
            grant: .none,
            now: now,
            rebaseInProgress: true
        )
        #expect(gated.override == .none)
        guard case .deny = gated.result.decision else {
            Issue.record("unwrap-limited checkout must stay deny during rebase")
            return
        }
    }

    @Test func decideKeepsResetHardDeniedDuringRebase() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let denied = deny(
            pack: .coreGit,
            pattern: "reset-hard",
            analysis: .git(.reset(mode: .hard, target: nil))
        )
        let gated = PolicyGate.decision(
            for: denied,
            cwd: wd("/tmp/ws"),
            allowlist: .empty,
            grant: .none,
            now: now,
            rebaseInProgress: true
        )
        #expect(gated.override == .none)
        guard case .deny = gated.result.decision else {
            Issue.record("reset --hard must stay deny during rebase")
            return
        }
    }

    @Test func applyRebaseRecoveryDoesNotConsumeStore() async throws {
        let grants = EphemeralAllowOnceTable()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let denied = checkoutDiscardDeny()
        #expect(
            await grants.plant(
                matchingView: denied.matchingView,
                cwd: wd("/tmp/ws"),
                codeHash: "rebase-recovery-test",
                now: now
            ) == .planted
        )
        let gated = await PolicyGate.consumingGrant(
            for: denied,
            cwd: wd("/tmp/ws"),
            grants: grants,
            now: now,
            rebaseInProgress: true
        )
        #expect(gated.override == .rebaseRecovery)
        #expect(gated.result.decision == .allow)
        #expect(
            await grants.consume(matchingView: denied.matchingView, cwd: wd("/tmp/ws"), now: now),
            "rebase recovery must not spend allow-once"
        )
    }
}

private func checkoutDiscardDeny() -> EvaluationResult {
    deny(
        pack: .coreGit,
        pattern: "checkout-discard",
        analysis: .git(.discardWorktree(pathspecs: ["file"], source: nil))
    )
}

private func deny(pack: PackID, pattern: String, analysis: SemanticAnalysis) -> EvaluationResult {
    EvaluationResult(
        outcome: .deny(
            Deny(ruleID: RuleID(pack: pack, pattern: pattern), reason: pattern),
            matched: nil
        ),
        matchingView: "git checkout -- file",
        analysis: analysis
    )
}

private func isolatedRebaseStore() throws -> AllowOnceStore {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-rebase-recovery-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return AllowOnceStore(baseDirectory: root)
}
