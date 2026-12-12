import Testing
import RVDomain
@testable import RVEngine

/// What a per-call `EvaluationMemo` keeps, and what it never keeps: a pack
/// scan the time budget cut short is this call's clock, not the command's.
@Suite("Evaluation memo")
struct EvaluationMemoTests {
    private func door(
        _ command: String, budget: PatternBudget = PatternBudget(), memo: inout EvaluationMemo
    ) throws -> EvaluationResult {
        let world = try semanticsSampleWorld()
        return evaluateWithSemantics(
            EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs),
            packs: world.packs, engine: world.engine, compiled: world.compiled,
            patternBudget: budget, memo: &memo
        )
    }

    @Test func aSpentBudgetIsNeverRemembered() throws {
        var memo = EvaluationMemo()
        let spent = try door("git status", budget: PatternBudget(totalCPU: .zero), memo: &memo)
        #expect(spent.decision == .indeterminate(.budgetExhausted))
        #expect(memo.packScans.isEmpty)
        let fresh = try door("git status", memo: &memo)
        #expect(fresh.decision == .allow)
        #expect(memo.packScans.count == 1)
    }

    /// A deny found after an earlier segment's search ran out of time may
    /// not be the rule a full search would have hit first: not pure.
    @Test func aTerminalAfterAnExhaustedSearchIsNotPure() {
        let deny = EvaluationResult(outcome: .plain)
        #expect(PackScan.terminal(deny, singleSegment: false, exhausted: false).isPure)
        #expect(PackScan.terminal(deny, singleSegment: false, exhausted: true).isPure == false)
    }

    @Test func aRepeatedCallReusesTheScanAndKeepsTheVerdict() throws {
        var memo = EvaluationMemo()
        let first = try door("cd /x && git reset --hard", memo: &memo)
        let scans = memo.packScans.count
        let again = try door("cd /x && git reset --hard", memo: &memo)
        #expect(first == again)
        #expect(memo.packScans.count == scans)
        guard case .deny(let deny) = again.decision else {
            Issue.record("git reset --hard must deny, got \(again.decision)")
            return
        }
        #expect(deny.ruleID == RuleID(pack: .coreGit, pattern: "reset-hard"))
    }

    @Test func aDisabledMemoKeepsNothing() throws {
        var memo = EvaluationMemo(enabled: false)
        let result = try door("git status && rm -rf build", memo: &memo)
        var fresh = EvaluationMemo()
        #expect(try door("git status && rm -rf build", memo: &fresh) == result)
        #expect(memo.packScans.isEmpty && memo.matchingViews.isEmpty && memo.unwraps.isEmpty)
        #expect(fresh.packScans.isEmpty == false)
    }

    @Test func theFoldedCatalogAnswersAsTheRuleTable() {
        let paths = [
            ".env", "a/.env.local", ".env.example", "~/.ssh/id_rsa", "/home/u/.ssh/config", "$HOME/.aws/credentials",
            "${HOME}/.kube/config", "~/.config/rv/config.json", "/home/u/.config/rv/workspaces/w/home/x",
            "/tmp/.password-store/x", "src/main.swift", "", "/", "~/.SSH/id_rsa", "x/.npmrc/",
        ]
        let catalog = SecretPathCatalog.dayOne
        for path in paths {
            #expect(catalog.firstMatch(of: path) == catalog.rules.first { $0.kind.matches(path) }, "\(path)")
        }
    }
}
