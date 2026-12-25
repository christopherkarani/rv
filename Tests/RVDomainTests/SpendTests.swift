import Foundation
import Testing
import RVTestLaws
@testable import RVDomain

@Suite("Spend: money, prices, budget, ledger")
struct SpendTests {
    @Test func moneyReadsWhatPeopleTypeAndShowsCents() {
        #expect(SpendMoney(parsing: "$20") == .dollars(20))
        #expect(SpendMoney(parsing: "20.5") == .dollars(20, cents: 50))
        #expect(SpendMoney(parsing: "$1,000") == .dollars(1_000))
        #expect(SpendMoney(parsing: "$0.75") == .dollars(0, cents: 75))
        for bad in ["", "$", "-5", "1.234", "abc", "$2e3", "1.2.3", "99999999"] {
            #expect(SpendMoney(parsing: bad) == nil, "\(bad)")
        }
        #expect(SpendMoney.dollars(12, cents: 40).display == "$12.40")
        #expect(SpendMoney.dollars(0, cents: 70).display == "$0.70")
        #expect(SpendMoney.dollars(1_284, cents: 33).display == "$1,284")
        #expect(SpendMoney.zero.display == "$0")
        #expect(SpendMoney(micros: 20_030_000).display == "$20.03")
        #expect(SpendMoney.dollars(20).displayShort == "$20")
        #expect(SpendMoney.dollars(20, cents: 5).displayShort == "$20.05")
    }

    @Test func pricesMatchTheLongestModelPrefix() throws {
        let table = SpendPriceTable.current
        let opus55 = try #require(table.price(for: "claude-opus-5-5"))
        #expect(table.price(for: "claude-opus-5-5-20261101") == opus55)
        #expect(table.price(for: "anthropic/claude-opus-5.5") == opus55)
        #expect(table.price(for: "claude-opus-5") != opus55)
        #expect(table.price(for: "claude-opus-50") == nil, "a prefix only matches at a word edge")
        #expect(table.price(for: "some-new-model") == nil, "no guess for a model the table doesn't know")
        // 1M output tokens on Opus 5.5 is $20.
        #expect(opus55.cost(of: SpendTokens(output: 1_000_000)) == .dollars(20))
        #expect(try #require(table.price(for: "claude-haiku-5-5")).cost(of: SpendTokens(cacheRead: 1_000_000)) == .dollars(0, cents: 1))
    }

    @Test func theBudgetWarnsAtEightyPercentAndStopsAtTheLine() {
        let today = SpendDay(year: 2026, month: 12, day: 20)
        let budget = SpendBudget(daily: .dollars(20))
        #expect(SpendBudget.none.verdict(spent: .dollars(500), on: today) == .noBudget)
        #expect(budget.verdict(spent: .dollars(15, cents: 99), on: today) == .under(spent: .dollars(15, cents: 99), limit: .dollars(20)))
        #expect(budget.verdict(spent: .dollars(16), on: today) == .warned(spent: .dollars(16), limit: .dollars(20)))
        #expect(budget.verdict(spent: .dollars(20), on: today).stops)
        #expect(budget.verdict(spent: SpendMoney(micros: 19_999_999), on: today).stops == false)
    }

    @Test func aRaiseLastsOneDay() {
        let today = SpendDay(year: 2026, month: 12, day: 20)
        let tomorrow = SpendDay(year: 2026, month: 12, day: 21)
        let budget = SpendBudget(daily: .dollars(20), raise: SpendRaise(day: today, amount: .dollars(10)))
        #expect(budget.limit(on: today) == .dollars(30))
        #expect(budget.limit(on: tomorrow) == .dollars(20))
        #expect(budget.verdict(spent: .dollars(20, cents: 3), on: today).stops == false)
    }

    @Test func theBudgetFileRoundTrips() throws {
        let budget = SpendBudget(daily: .dollars(20), raise: SpendRaise(day: SpendDay(year: 2026, month: 12, day: 20), amount: .dollars(10)))
        let data = try JSONEncoder().encode(budget)
        #expect(try JSONDecoder().decode(SpendBudget.self, from: data) == budget)
        let bare = try JSONDecoder().decode(SpendBudget.self, from: Data("{}".utf8))
        #expect(bare == .none)
    }

    @Test func theLedgerSplitsPlanWorkFromKeyMoneyAndCountsUnpricedCalls() {
        let day = SpendDay(year: 2026, month: 12, day: 20)
        func sample(_ agent: String, _ model: String?, out: Int64, payer: SpendPayer, call: String?, cost: SpendMoney? = nil) -> SpendSample {
            SpendSample(agent: agent, project: "/p/\(agent)", source: "box/\(agent)", callID: call, at: 0, model: model,
                        tokens: SpendTokens(output: out), reportedCost: cost, payer: payer)
        }
        let ledger = SpendLedger(samples: [
            sample("claude", "claude-opus-5-5", out: 100_000, payer: .plan, call: "a"),
            sample("claude", "claude-opus-5-5", out: 200_000, payer: .plan, call: "a"),
            sample("pi", "x", out: 10, payer: .key, call: "b", cost: .dollars(1, cents: 50)),
            sample("codex", "gpt-unknown", out: 1_000, payer: .plan, call: nil),
        ])
        let total = ledger.total(on: day) { _ in day }
        #expect(total.plan == .dollars(4))
        #expect(total.key == .dollars(1, cents: 50))
        #expect(total.money == .dollars(5, cents: 50))
        #expect(total.unpricedCalls == 1)
        #expect(total.tokens == 201_010)
        #expect(total.rows.map(\.agent) == ["claude", "pi", "codex"])
        #expect(total.rows.first?.moneyDisplay == "≈ $4.00")
        #expect(total.rows.dropFirst().first?.moneyDisplay == "$1.50")
    }

    /// Same agent, same dollars: the folder decides, not the run's hash seed.
    @Test func equalRowsKeepOneOrder() {
        let folders = (0..<12).map { "/p/\(Character(UnicodeScalar(97 + UInt8($0))))" }
        let ledger = SpendLedger(samples: folders.shuffled().map {
            SpendSample(agent: "codex", project: $0, source: $0, callID: nil, at: 0, model: "gpt-unknown",
                        tokens: SpendTokens(output: 1), reportedCost: nil, payer: .plan)
        })
        let day = SpendDay(year: 2026, month: 12, day: 20)
        #expect(ledger.total(on: day) { _ in day }.rows.map(\.project) == folders)
    }

    @Test func tokensReadShort() {
        #expect(spendTokensDisplay(1_940_000) == "1.9M tokens")
        #expect(spendTokensDisplay(840_400) == "840K tokens")
        #expect(spendTokensDisplay(999_499) == "999K tokens")
        #expect(spendTokensDisplay(999_500) == "1.0M tokens")
        #expect(spendTokensDisplay(312) == "312 tokens")
    }
}

/// Hand-written `<` on spend values keep the strict-total-order laws.
@Suite struct SpendComparableLawTests {
    @Test func spendMoney() {
        let samples = [SpendMoney(micros: -1), .zero, SpendMoney(micros: 1), .dollars(20), .dollars(20, cents: 1)]
        #expect(strictTotalOrderViolations(samples) == [])
    }

    @Test func spendDay() {
        let samples = [
            SpendDay(year: 2026, month: 12, day: 20), SpendDay(year: 2026, month: 12, day: 21),
            SpendDay(year: 2026, month: 11, day: 21), SpendDay(year: 2027, month: 1, day: 1),
            SpendDay(year: 2025, month: 12, day: 20),
        ]
        #expect(strictTotalOrderViolations(samples) == [])
    }
}
