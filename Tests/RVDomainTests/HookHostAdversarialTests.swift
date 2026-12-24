import Testing
import RVDomain

/// Step 8 F1: caller-selected `HookHost` is metadata/routing, never human
/// authority. A `mandatoryHuman` ASK must never become quiet ALLOW because
/// of the supplied host or pause profile.
@Suite("Step 8 F1 HookHost adversarial")
struct HookHostAdversarialTests {
    private let askDeny = Deny(
        ruleID: RuleID(pack: PackID(unchecked: "builtin.action"), pattern: "remote-branch-mutation"),
        reason: "Remote branch mutation requires a human."
    )

    /// Incomplete evaluation with a human review attached still denies.
    @Test func mandatoryHuman_indeterminate_denies() throws {
        let cwd = try #require(WorkingDirectory(validating: "/tmp/ws"))
        let incomplete = EvaluationResult(
            outcome: .indeterminate(.commandTooLarge),
            matchingView: MatchingView("git push --force origin topic"),
            analysis: .unknown,
            boundReview: .mandatoryHuman(askDeny)
        )
        let verdict = HookAuthorization.project(result: incomplete, cwd: cwd).verdict
        #expect(verdict != .allow)
        #expect(verdict == .deny)
    }

    /// Malformed agent tags are rejected before they can select anything.
    @Test(arguments: ["", "a/b", "a b", "a;b", "a:b", String(repeating: "a", count: 33)])
    func malformedAgentTag_isRejected(_ tag: String) {
        #expect(AgentTagValidator.isValid(tag) == false)
    }
}
