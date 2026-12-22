import Foundation
import Testing
import RVDomain
@testable import RVEngine

/// ICU backtracking is bounded by one work budget per request: a search
/// past its own cap or the request's total is `.exhausted`. Exhaustion never
/// allows, never skips the remaining deny rules, and never downgrades a deny.
@Suite("Pattern time bound")
struct PatternTimeBoundTests {
    /// Exponential on a near-miss subject; never finishes unbounded.
    private let catastrophic = #"(a+)+$"#
    private let nearMiss = String(repeating: "a", count: 40) + "b"

    @Test func icuSearch_pastPerSearchCap_isExhausted() throws {
        let engine = ICUPatternEngine()
        let compiled = try engine.compile(catastrophic)
        var budget = PatternBudget(perSearchWork: 100)
        let started = ContinuousClock.now
        #expect(engine.search(compiled, in: nearMiss, budget: &budget) == .exhausted)
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test func icuSearch_spentBudget_isExhaustedWithoutSearching() throws {
        let engine = ICUPatternEngine()
        let compiled = try engine.compile(#"git\s+status"#)
        var budget = PatternBudget(totalWork: 0)
        #expect(budget.isSpent)
        #expect(engine.search(compiled, in: "git status", budget: &budget) == .exhausted)
    }

    @Test func icuSearch_withinBudget_matchesLikeFirstMatch() throws {
        let engine = ICUPatternEngine()
        let compiled = try engine.compile(#"git\s+reset\s+--hard"#)
        let text = "cd x && git reset --hard"
        var budget = PatternBudget()
        guard case .match(let range) = engine.search(compiled, in: text, budget: &budget) else {
            Issue.record("expected a match")
            return
        }
        #expect(range == engine.firstMatch(compiled, in: text))
        #expect(engine.search(compiled, in: "git status", budget: &budget) == .noMatch)
    }

    @Test func budget_isSharedAcrossSearches() throws {
        let engine = ICUPatternEngine()
        let compiled = try engine.compile(catastrophic)
        var budget = PatternBudget(totalWork: 150, perSearchWork: 100)
        _ = engine.search(compiled, in: nearMiss, budget: &budget)
        _ = engine.search(compiled, in: nearMiss, budget: &budget)
        #expect(budget.isSpent)
    }

    @Test func evaluate_catastrophicDestructivePattern_isIndeterminateNotAllow() throws {
        let result = try evaluateWithSinglePack(
            safe: [], destructive: [catastrophic], command: "rm " + nearMiss)
        #expect(result.decision == .indeterminate(.budgetExhausted))
    }

    @Test func evaluate_catastrophicSafePattern_neverVouches() throws {
        let result = try evaluateWithSinglePack(
            safe: [#"rm\s+(a+)+$"#], destructive: [#"rm\s+-rf"#], command: "rm " + nearMiss)
        #expect(result.decision == .indeterminate(.budgetExhausted))
    }

    @Test func evaluate_exhaustedSafePattern_stillDenies() throws {
        let result = try evaluateWithSinglePack(
            safe: [#"rm\s+(a+)+$"#], destructive: [#"rm\s+a"#], command: "rm " + nearMiss)
        #expect(deniedRule(result) == "core.filesystem:rule-0")
    }

    @Test func evaluate_exhaustedEarlierDestructiveRule_laterRuleStillDenies() throws {
        let result = try evaluateWithSinglePack(
            safe: [], destructive: [catastrophic, #"rm\s+a"#], command: "rm " + nearMiss)
        #expect(deniedRule(result) == "core.filesystem:rule-1")
    }

    @Test func evaluate_exhaustionInSegmentPass_laterSegmentStillDenies() throws {
        let result = try evaluateWithSinglePack(
            safe: [], destructive: [catastrophic], command: "rm \(nearMiss); git reset --hard")
        #expect(deniedRule(result) == "core.git:reset-hard")
    }

    /// rvd passes the hook client's deadline: past it no search starts, so
    /// an abandoned evaluation stops early and cannot end in an allow.
    @Test func hardDeadline_pullsTheWallCeilingIn() throws {
        #expect(PatternBudget(hardDeadline: .now - .seconds(1)).isSpent)
        #expect(PatternBudget(hardDeadline: .now + .seconds(60)).isSpent == false)
        let engine = ICUPatternEngine()
        let compiled = try engine.compile(catastrophic)
        var budget = PatternBudget(
            totalWork: .max, perSearchWork: .max, perSearchCPU: .seconds(30), hardDeadline: .now + .milliseconds(50))
        let started = ContinuousClock.now
        #expect(engine.search(compiled, in: nearMiss, budget: &budget) == .exhausted)
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test func evaluate_pastHardDeadline_isNotAllow() throws {
        let result = try evaluateWithSinglePack(
            safe: [], destructive: [#"rm\s+-rf"#], command: "rm a",
            budget: PatternBudget(hardDeadline: .now - .seconds(1)))
        #expect(result.decision == .indeterminate(.budgetExhausted))
    }

    private func deniedRule(_ result: EvaluationResult) -> String? {
        guard case .deny(let deny) = result.decision else { return nil }
        return deny.ruleID.rawValue
    }

    private func evaluateWithSinglePack(
        safe: [String],
        destructive: [String],
        command: String,
        budget: PatternBudget = PatternBudget(perSearchWork: 100)
    ) throws -> EvaluationResult {
        var packs = [PackSnapshot(
            id: .coreGit,
            name: "git",
            description: "git",
            keywords: ["git"],
            safe: [],
            destructive: [DestructiveRule(name: "reset-hard", pattern: #"git\s+reset\s+--hard"#, severity: .critical, reason: "g")]
        )]
        packs.append(PackSnapshot(
            id: .coreFilesystem,
            name: "fs",
            description: "fs",
            keywords: ["rm"],
            safe: safe.enumerated().map { NamedPattern(name: "safe-\($0.offset)", pattern: $0.element) },
            destructive: destructive.enumerated().map {
                DestructiveRule(name: "rule-\($0.offset)", pattern: $0.element, severity: .high, reason: "r")
            } + [DestructiveRule(name: "fork-bomb", pattern: "(?!)", severity: .critical, reason: "f")]
        ))
        let engine = ICUPatternEngine()
        let compiled = try CompiledPacks<ICUCompiledPattern>.compile(packs: packs, using: engine)
        return evaluate(
            EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: [.coreFilesystem, .coreGit]),
            packs: packs,
            engine: engine,
            compiled: compiled,
            patternBudget: budget
        )
    }
}

/// The budget counts ICU's work, not time: the same search charges the
/// same amount on any machine, a busy one included, and only work it has
/// certainly done is charged.
@Suite("Pattern work bound")
struct PatternWorkBoundTests {
    private let catastrophic = #"(a+)+$"#
    private let nearMiss = String(repeating: "a", count: 40) + "b"
    /// A thread clock that never moves: a machine infinitely fast, or one
    /// with no thread clock. Only work can stop a search here.
    private static let frozenCPU: @Sendable () -> Double = { 0 }
    /// A thread clock running a thousand times wall time: a core so loaded
    /// that every search looks a thousand times slower than it is.
    private static func loadedCPU() -> @Sendable () -> Double {
        let origin = ContinuousClock.now
        return {
            let parts = (ContinuousClock.now - origin).components
            return (Double(parts.seconds) + Double(parts.attoseconds) / 1e18) * 1000
        }
    }

    @Test func aRunawaySearchStopsOnWorkAloneAndChargesTheSameEveryTime() throws {
        let engine = ICUPatternEngine()
        let compiled = try engine.compile(catastrophic)
        var spent: [Int] = []
        for clock in [Self.frozenCPU, Self.loadedCPU(), Self.frozenCPU] {
            var budget = PatternBudget(perSearchWork: 100, cpuNow: clock)
            #expect(engine.search(compiled, in: nearMiss, budget: &budget) == .exhausted)
            spent.append(budget.spent)
        }
        #expect(spent.allSatisfy { $0 == spent[0] && $0 > 100 }, "\(spent)")
    }

    /// One report per start position is free: a scan over a long ordinary
    /// command charges nothing, however slow the core.
    @Test func aLongOrdinaryScanChargesNothing() throws {
        let engine = ICUPatternEngine()
        let compiled = try engine.compile(#"git\s+reset\s+--hard"#)
        let text = (0..<60).map { "ls dir\($0) | grep -v x\($0) | wc -l;" }.joined(separator: " ")
        #expect(text.utf8.count > 1_500)
        var budget = PatternBudget(perSearchWork: 0, cpuNow: Self.loadedCPU())
        #expect(engine.search(compiled, in: text, budget: &budget) == .noMatch)
        #expect(budget.spent == 0)
    }

    /// Owner's Mac, build 34: a fixed 10,000 a request stopped ordinary
    /// commands of 600 to 2,200 characters, quiet or loaded, where ICU
    /// reports a little past the start positions. A cadence of one report
    /// in eleven past them, over hundreds of searches of a 2,200-unit
    /// command, stays inside the budget: it grows with the text scanned.
    @Test func aFinerCadenceOverALongOrdinaryCommandStaysInBudget() {
        var budget = PatternBudget(cpuNow: Self.frozenCPU)
        let units = 2_200
        for _ in 0..<1_000 {
            var search = budget.beginSearch(textUnits: units)
            let reports = (units + 1) + (units + 1) / 11
            let stopped = (0..<reports).contains { _ in search.progress() }
            #expect(stopped == false)
            budget.finish(search)
        }
        #expect(budget.spent > PatternBudget.defaultTotalWork)
        #expect(budget.isSpent == false)
    }

    /// Runaway work outgrows the text: a search over 6,000 units charging
    /// 0.6 a position (a padded `rm -rrr…` on Linux) still meets its cap,
    /// and so does a request that keeps charging past its rate.
    @Test func runawayWorkStillMeetsTheTextScaledCaps() {
        var budget = PatternBudget(cpuNow: Self.frozenCPU)
        let units = 6_000
        var search = budget.beginSearch(textUnits: units)
        let stopped = (0..<(units + 1 + units * 6 / 10)).contains { _ in search.progress() }
        #expect(stopped)
        budget.finish(search)

        var request = PatternBudget(cpuNow: Self.frozenCPU)
        var searches = 0
        while request.isSpent == false, searches < 10_000 {
            var next = request.beginSearch(textUnits: 100)
            _ = (0..<(101 + 1_000)).contains { _ in next.progress() }
            request.finish(next)
            searches += 1
        }
        #expect(request.isSpent)
        #expect(searches < 10_000)
    }

    /// Work the count cannot prove still ends: past the per-search thread
    /// CPU backstop the search is `.exhausted`.
    @Test func theCPUBackstopEndsASearchTheCountCannotProve() throws {
        let engine = ICUPatternEngine()
        let compiled = try engine.compile(catastrophic)
        var budget = PatternBudget(totalWork: .max, perSearchWork: .max, perSearchCPU: .milliseconds(20))
        let started = ContinuousClock.now
        #expect(engine.search(compiled, in: nearMiss, budget: &budget) == .exhausted)
        #expect(ContinuousClock.now - started < .seconds(5))
    }
}
