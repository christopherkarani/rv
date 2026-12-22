import Testing
import RVDomain
import RVEngine

/// `judgingHiddenCommands` with a stand-in door: which body verdict stands.
@Suite("Hidden commands")
struct HiddenCommandTests {
    static let allow = EvaluationResult(outcome: .plain)
    static let unpinned = EvaluationResult(
        outcome: .deny(Deny(ruleID: RuleID(pack: .coreGit, pattern: "push-force-long"), reason: "force"), matched: nil))
    static let pinned = EvaluationResult(
        outcome: .deny(Deny(ruleID: RuleID(pack: .coreSecrets, pattern: "id-rsa"), reason: "secret"), matched: nil))
    static let unsure = EvaluationResult(outcome: .indeterminate(.selfProtection))

    static func judged(_ command: String, _ verdicts: [String: EvaluationResult]) -> EvaluationResult {
        var written = allow
        written.matchingView = MatchingView(command)
        return judgingHiddenCommands(written, command: ShellCommand(rawValue: command)) { inner in
            verdicts[inner.rawValue] ?? allow
        }
    }

    /// An indeterminate beats a deny no grant lifts, which beats a deny a
    /// person may unlock, wherever each body sits.
    @Test func theStrongestBodyVerdictStands() {
        let three = ["a": Self.unpinned, "b": Self.unsure, "c": Self.pinned]
        #expect(Self.judged("echo $(a) $(b) $(c)", three).decision == Self.unsure.decision)
        #expect(Self.judged("echo $(c) $(b) $(a)", three).decision == Self.unsure.decision)
        #expect(Self.judged("echo $(a) $(c)", three).decision == Self.pinned.decision)
        #expect(Self.judged("echo $(c) $(a)", three).decision == Self.pinned.decision)
        #expect(Self.judged("echo $(a) $(x)", three).decision == Self.unpinned.decision)
    }

    /// Two bodies that deny are judged again as one script, so a reader
    /// that cuts one deny still sees the other; a weaker joint verdict
    /// never replaces the strongest, which still names both.
    @Test func bodiesThatDenyAreJudgedTogether() {
        var verdicts = ["a": Self.unpinned, "c": Self.pinned, "a\nc": Self.pinned]
        let together = Self.judged("echo $(a) $(c)", verdicts)
        #expect(together.judgedText == ShellCommand(rawValue: "a\nc"))
        verdicts["a\nc"] = Self.unpinned
        let kept = Self.judged("echo $(a) $(c)", verdicts)
        #expect(kept.decision == Self.pinned.decision)
        #expect(kept.judgedText == ShellCommand(rawValue: "a\nc"))
    }

    /// The written matching view stays the grant key; the body is named.
    @Test func aBodyVerdictNamesItsText() {
        let result = Self.judged("echo $(c)", ["c": Self.pinned])
        #expect(result.matchingView == MatchingView("echo $(c)"))
        #expect(result.judgedText == ShellCommand(rawValue: "c"))
        #expect(Self.judged("echo $(c)", [:]).judgedText == nil)
    }

    /// Only an allow is reconsidered.
    @Test func aWrittenStopStands() {
        var written = Self.unsure
        written.matchingView = MatchingView("echo $(c)")
        let result = judgingHiddenCommands(written, command: ShellCommand(rawValue: "echo $(c)")) { _ in Self.pinned }
        #expect(result.decision == Self.unsure.decision)
    }
}
