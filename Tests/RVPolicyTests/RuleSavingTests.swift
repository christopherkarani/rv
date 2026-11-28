import Foundation
import Testing
import RVDomain
@testable import RVPolicy

/// F4 review (Q4): a rule saved without the owner never stops agents for good.
@Suite("rv rule saving")
struct RuleSavingTests {
    static let now = Date(timeIntervalSince1970: 1_764_250_000)
    static let push: PolicyPredicate = .gitPush(force: .any, branch: nil)

    static func rule(_ verdict: TypedRuleVerdict, _ predicate: PolicyPredicate = push, expires: Date? = nil)
        -> PolicyDocumentRule {
        PolicyDocumentRule(
            id: RuleID(pack: .typedGit, pattern: "t-\(verdict.rawValue)"), verdict: verdict, predicate: predicate,
            expiresAt: expires)
    }

    static func saved(_ plan: RuleSavePlan) -> PolicyDocumentRule? {
        guard case .save(_, let rule, _) = plan else { return nil }
        return rule
    }

    @Test func anUnconfirmedRuleEndsInAnHourAndAConfirmedOneNever() throws {
        let agent = try #require(Self.saved(RuleSaving.plan(Self.rule(.deny), into: [], confirmed: false, now: Self.now)))
        #expect(agent.expiresAt == Self.now.addingTimeInterval(3600))
        #expect(agent.isLive(at: Self.now.addingTimeInterval(3599)))
        #expect(agent.isLive(at: Self.now.addingTimeInterval(3600)) == false)
        let owner = try #require(Self.saved(RuleSaving.plan(Self.rule(.deny), into: [], confirmed: true, now: Self.now)))
        #expect(owner.expiresAt == nil)
    }

    @Test func anAgentNeverReplacesTheOwnersSofterRule() {
        let plan = RuleSaving.plan(Self.rule(.deny), into: [Self.rule(.ask)], confirmed: false, now: Self.now)
        #expect(plan == .ownerDecides(.ownersSofterRule))
    }

    @Test func anAgentsStricterRuleOverAnAgentsRuleIsNeverLonger() throws {
        let end = Self.now.addingTimeInterval(600)
        let plan = RuleSaving.plan(Self.rule(.deny), into: [Self.rule(.ask, expires: end)], confirmed: false, now: Self.now)
        guard case .save(let rules, let rule, let displaced) = plan else {
            Issue.record("expected a save")
            return
        }
        #expect(rule.expiresAt == end)
        #expect(displaced == Self.rule(.ask, expires: end))
        #expect(rules == [rule])
    }

    /// An agent saving again as each hour ends cannot keep a rule for good.
    @Test func anotherAgentRuleSoonAfterOneEndedWaitsForTheOwner() {
        let ended = Self.rule(.deny, expires: Self.now.addingTimeInterval(-60))
        #expect(RuleSaving.plan(Self.rule(.deny), into: [ended], confirmed: false, now: Self.now) == .ownerDecides(.cooldown))
        let later = Self.now.addingTimeInterval(6 * 3600)
        #expect(Self.saved(RuleSaving.plan(Self.rule(.deny), into: [ended], confirmed: false, now: later)) != nil)
        // The owner is never held by the cooldown.
        #expect(Self.saved(RuleSaving.plan(Self.rule(.deny), into: [ended], confirmed: true, now: Self.now))?.expiresAt == nil)
    }

    @Test func theOwnerMakesAnAgentsRulePermanentAndOtherwiseItIsAlreadyOn() {
        let agents = Self.rule(.deny, expires: Self.now.addingTimeInterval(600))
        #expect(Self.saved(RuleSaving.plan(Self.rule(.deny), into: [agents], confirmed: true, now: Self.now))?.expiresAt == nil)
        #expect(RuleSaving.plan(Self.rule(.ask), into: [agents], confirmed: false, now: Self.now) == .alreadyOn)
        #expect(RuleSaving.plan(Self.rule(.deny), into: [Self.rule(.deny)], confirmed: true, now: Self.now) == .alreadyOn)
    }

    @Test func anEndedRuleNeverMatchesAndTheMergeTreatsItAsAbsent() {
        let ended = Self.rule(.deny, expires: Self.now.addingTimeInterval(-1))
        let document = PolicyDocument(rules: [ended])
        #expect(document.typedRules(origin: .machine, at: Self.now).isEmpty)
        let merged = PolicyDocumentTOML.mergeLayer(existing: [ended], incoming: [Self.rule(.ask)], now: Self.now)
        #expect(merged == [Self.rule(.ask)])
        // A permanent rule as strict replaces a rule that ends.
        let ends = Self.rule(.deny, expires: Self.now.addingTimeInterval(60))
        #expect(PolicyDocumentTOML.mergeLayer(existing: [ends], incoming: [Self.rule(.deny)], now: Self.now) == [Self.rule(.deny)])
        #expect(PolicyDocumentTOML.mergeLayer(existing: [Self.rule(.deny)], incoming: [ends], now: Self.now) == [Self.rule(.deny)])
    }

    @Test func theEndIsStoredAndHashed() throws {
        let ends = Self.rule(.deny, expires: Self.now.addingTimeInterval(3600))
        let text = PolicyDocumentTOML.render(PolicyDocument(rules: [ends]))
        #expect(text.contains("expires_at = \"1764253600\""))
        #expect(try PolicyDocumentTOML.parse(text).rules == [ends])
        #expect(PolicyRevisionIdentity.hash(PolicyDocument(rules: [ends]))
            != PolicyRevisionIdentity.hash(PolicyDocument(rules: [Self.rule(.deny)])))
        #expect(throws: PolicyDocumentError.self) {
            try PolicyDocumentTOML.parse(text.replacingOccurrences(of: "1764253600", with: "soon"))
        }
    }
}
