import Testing
@testable import RVDomain

/// The one predicate `rv unlock CODE --always`, rvd and the stop card share:
/// never always for a stop that loses work, rewrites a shared branch,
/// touches secrets or rv's own files, or that rv cannot read.
@Suite("Always-allow refusal")
struct AlwaysAllowRefusalTests {
    static func id(_ rule: String) throws -> RuleID { try #require(RuleID(rawValue: rule)) }

    static func deny(_ rule: String) throws -> EvaluationResult {
        let id = try Self.id(rule)
        return EvaluationResult(
            outcome: .deny(Deny(ruleID: id, reason: "x"), matched: RuleMatch(ruleID: id, severity: .critical, reason: "x")))
    }

    @Test(arguments: [
        "core.git:reset-hard", "core.git:reset-merge", "core.git:checkout-discard", "core.git:checkout-ref-discard",
        "core.git:restore-worktree", "core.git:restore-worktree-explicit", "core.git:clean-force",
        "core.git:stash-clear",
    ])
    func workLosingRulesNeverAlways(_ rule: String) throws {
        #expect(AlwaysAllowRefusal.refusal(for: try Self.id(rule)) == .losesWork)
        #expect(AlwaysAllowRefusal.refusal(for: try Self.deny(rule)) == .losesWork)
    }

    @Test(arguments: [
        "core.git:push-force-long", "core.git:push-force-short", "strict_git:push-force-any", "strict_git:push-main",
        "builtin.action:remote-shared-branch-mutation",
    ])
    func sharedBranchRulesNeverAlways(_ rule: String) throws {
        #expect(AlwaysAllowRefusal.refusal(for: try Self.id(rule)) == .rewritesShared)
        #expect(AlwaysAllowRefusal.refusal(for: try Self.deny(rule)) == .rewritesShared)
    }

    @Test func secretsProtectedUnreadablePinnedAndUnfinishedAreRefused() throws {
        #expect(AlwaysAllowRefusal.refusal(for: try Self.deny("core.secrets:ssh-private-key")) == .protected)
        #expect(AlwaysAllowRefusal.refusal(for: try Self.deny(BuiltinRule.unwrapLimited.ruleID.rawValue)) == .unreadable)
        #expect(AlwaysAllowRefusal.refusal(for: EvaluationResult(outcome: .indeterminate(.selfProtection))) == .unreadable)
        #expect(AlwaysAllowRefusal.refusal(for: EvaluationResult(outcome: .indeterminate(.budgetExhausted))) == .unreadable)
        // Any other builtin deny is pinned.
        #expect(AlwaysAllowRefusal.refusal(for: try Self.deny("builtin.action:out-of-repo-write")) == .pinned)
        #expect(AlwaysAllowRefusal.refusal(for: EvaluationResult(outcome: .plain)) == .notStopped)
    }

    @Test(arguments: ["core.filesystem:rm-rf-general", "cloud.aws:s3-rm-recursive", "core.git:branch-force-delete"])
    func ordinaryUnlockableStopsMayBeAlways(_ rule: String) throws {
        #expect(AlwaysAllowRefusal.refusal(for: try Self.deny(rule)) == nil)
        #expect(StopReach(rule: try Self.id(rule)).allowsAlways)
    }

    @Test func eachLineNamesTheOnceWayOnlyWhereItWorks() {
        #expect(AlwaysAllowRefusal.losesWork.line(code: "7f3a2c")
            == "No always for this one: it loses work. Once: rv unlock 7f3a2c")
        for refusal in AlwaysAllowRefusal.allCases {
            #expect(refusal.line(code: "7f3a2c").contains("rv unlock 7f3a2c") == refusal.onceStillWorks, "\(refusal)")
        }
    }
}

extension AlwaysAllowRefusalTests {
    @Test func protectedPathMutationIsProtected() throws {
        #expect(AlwaysAllowRefusal.refusal(for: try Self.deny(BuiltinRule.protectedPathMutation.ruleID.rawValue)) == .protected)
    }
}
