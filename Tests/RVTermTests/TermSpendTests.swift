import Foundation
import Testing
@testable import RVTerm

/// Spend in rv term (`rv budget`, mockup "rv term, near the line"): a
/// Spent row under Today, $ on each run, the headline past 80%, and b.
@Suite("rv term spend")
struct TermSpendTests {
    static func state(_ spend: TermSpend?) -> TermState {
        var state = TermGlanceTests.withStranded()
        state.spend = spend
        return state
    }

    @Test func noSpendLeavesGlanceAsItWas() {
        let lines = TermRunTests.text(Self.state(nil), width: 132, height: 30)
        #expect(!lines.contains { $0.contains("Spent") })
        #expect(lines.contains { $0.contains("ctrl-k everything") })
    }

    @Test func spentRowCardMoneyAndHeadlinePastEightyPercent() {
        let live = Self.state(nil).glanceGroups.live.first?.id ?? ""
        let spend = TermSpend(money: "≈ $16.20", limit: "$20", percent: 81, line: .warned,
                              runs: [live: "≈ $5.10", "0a3c9": "≈ $0.70"])
        let lines = TermRunTests.text(Self.state(spend), width: 132, height: 30)
        #expect(lines.contains { $0.contains("Spent   ≈ $16.20 of $20  ━") && $0.contains("81% · resets 00:00") })
        #expect(lines.contains { $0.contains("You've used 81% of today's budget.") })
        #expect(!lines.contains { $0.contains("Nothing needs you.") })
        #expect(lines.contains { $0.contains("● claude") && $0.trimmingCharacters(in: .whitespaces).hasSuffix("·  ≈ $5.10") })
        #expect(lines.contains { $0.contains("   3    claude    app") && $0.contains("≈ $0.70") })
        #expect(lines.contains { $0.contains("b budget") })
        #expect(lines.allSatisfy { $0.count <= 132 })
    }

    @Test func bOnGlanceSaysWhereTodayStands() {
        var state = Self.state(TermSpend(money: "$21.00", limit: "$20", percent: 105, line: .spent))
        _ = state.press(.boxOnly, width: 132)
        #expect(state.navigation.current == .glance)
        #expect(state.message?.command == "rv budget +10 today")
        let lines = TermRunTests.text(state, width: 132, height: 30)
        #expect(lines.contains { $0.contains("Today's budget is spent: $21.00 of $20.") })
    }

    @Test func narrowStillFits() {
        let spend = TermSpend(money: "$3.00", limit: "$20", percent: 15, line: .under)
        let lines = TermRunTests.text(Self.state(spend), width: 80, height: 24)
        #expect(lines.allSatisfy { $0.count <= 80 })
        #expect(lines.contains { $0.contains("Spent   $3.00 of $20") })
    }
}
