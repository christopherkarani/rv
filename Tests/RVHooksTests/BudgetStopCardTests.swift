import Testing
import RVDomain
@testable import RVHooks

/// The budget stop (`rv usage`): the same plain card as every stop, with
/// the amounts as its one fact, and only the owner can raise it.
@Suite("Budget stop card")
struct BudgetStopCardTests {
    @Test func theCardSaysTheBudgetIsSpentAndWhoRaisesIt() {
        let voice = StopVoice(owner: OwnerName(gecos: "Chris Karani,,,")) { _ in nil }
        let deny = Deny(ruleID: BuiltinRule.budgetSpent.ruleID, reason: "today's budget is spent · ≈ $20.03 of $20 today")
        let card = stopCard(command: ShellCommand(rawValue: "swift test --filter Settings"), deny: deny, voice: voice)
        #expect(card.personText == """
            ✕ rv stopped this · today's budget is spent
              swift test --filter Settings
              ≈ $20.03 of $20 today

              You    raise it yourself, in your terminal: rv usage +10 today
            """)
        #expect(card.agentText == """
            ✕ rv stopped this · today's budget is spent
              swift test --filter Settings
              ≈ $20.03 of $20 today
            Don't retry it or reword it. Tell Chris today's budget is spent and where you got to, then stop. Only Chris can raise it.
            """)
    }
}
