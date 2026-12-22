import Foundation
import RVDomain
import RVIsolation
import Testing
@testable import RVService

/// rvd's budget stop: a command rv would let run gets the budget card when
/// today's spend is at the line; a stop rv already made stays; counting
/// never stops on a guess.
@Suite("Spend gate")
struct SpendGateTests {
    final class Scratch {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-spend-gate-\(UUID().uuidString)")
        var config: URL { root.appendingPathComponent("config") }
        var steps: URL { root.appendingPathComponent("microvm/steps/0123abcd") }
        deinit { try? FileManager.default.removeItem(at: root) }

        /// One Claude call of `outputTokens` on Opus 5.5 ($20 per million out), at `at`.
        func spend(outputTokens: Int, at: Double, id: String) throws {
            try FileManager.default.createDirectory(at: steps, withIntermediateDirectories: true)
            let log = try #require(BoxStepsLog(".claude/projects/-p/a.jsonl"))
            let file = steps.appendingPathComponent(BoxStepsRecord.fileName(log))
            if FileManager.default.fileExists(atPath: file.path) == false {
                #expect(FileManager.default.createFile(atPath: file.path, contents: nil))
            }
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(#"{"t":\#(at),"k":"use","id":"\#(id)","m":"claude-opus-5-5","o":\#(outputTokens)}"#.utf8 + [0x0A]))
            try handle.close()
        }

        func gate(now: Double) -> SpendGate {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "Africa/Nairobi") ?? .current
            return SpendGate(
                mirror: SpendMirror(stateRoot: root.appendingPathComponent("microvm").path),
                budgetFile: SpendBudgetFile(configDirectory: config), calendar: SpendCalendar(calendar: calendar),
                refresh: 0, now: { now })
        }
    }

    static let now = 1_797_760_800.0 // 20 Dec 2026, 13:00 in Nairobi
    static let allow = EvaluationResult(outcome: .plain, matchingView: MatchingView("ls"))

    @Test func noBudgetNeverStops() throws {
        let scratch = Scratch()
        try scratch.spend(outputTokens: 10_000_000, at: Self.now, id: "a")
        #expect(scratch.gate(now: Self.now).stop() == nil)
    }

    @Test func atTheLineAnAllowBecomesTheBudgetStop() throws {
        let scratch = Scratch()
        #expect(SpendBudgetFile(configDirectory: scratch.config).save(SpendBudget(daily: .dollars(20))))
        try scratch.spend(outputTokens: 999_000, at: Self.now - 60, id: "a") // $19.98
        let gate = scratch.gate(now: Self.now)
        #expect(gate.stop() == nil)
        #expect(SpendGate.gate(Self.allow, stop: gate.stop()) == Self.allow)
        if case .warned = gate.today().verdict {} else { Issue.record("past 80% is a warning: \(gate.today().verdict)") }

        try scratch.spend(outputTokens: 2_000, at: Self.now, id: "b") // + $0.04
        let stop = try #require(gate.stop())
        #expect(stop.ruleID == BuiltinRule.budgetSpent.ruleID)
        #expect(stop.reason == "today's budget is spent · ≈ $20.02 of $20 today")
        let gated = SpendGate.gate(Self.allow, stop: stop)
        #expect(gated.decision == .deny(stop))
        #expect(gated.matchingView == Self.allow.matchingView)
    }

    @Test func aStopRvAlreadyMadeStaysAsItWas() {
        let stop = Deny(ruleID: BuiltinRule.budgetSpent.ruleID, reason: "today's budget is spent · $21 of $20 today")
        let rule = Deny(ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"), reason: "discards work")
        let denied = EvaluationResult(outcome: .deny(rule, matched: nil))
        #expect(SpendGate.gate(denied, stop: stop) == denied)
        let cannotCheck = EvaluationResult(outcome: .indeterminate(.selfProtection))
        #expect(SpendGate.gate(cannotCheck, stop: stop) == cannotCheck)
    }

    @Test func yesterdaysSpendAndARaiseDontStopToday() throws {
        let scratch = Scratch()
        try scratch.spend(outputTokens: 2_000_000, at: Self.now - 86_400, id: "old") // $40 yesterday
        try scratch.spend(outputTokens: 1_100_000, at: Self.now, id: "a") // $22 today
        let today = SpendDay(year: 2026, month: 12, day: 20)
        #expect(SpendBudgetFile(configDirectory: scratch.config).save(
            SpendBudget(daily: .dollars(20), raise: SpendRaise(day: today, amount: .dollars(10)))))
        #expect(scratch.gate(now: Self.now).stop() == nil)
    }

    @Test func aBudgetFileRvCantReadNeverStops() throws {
        let scratch = Scratch()
        try FileManager.default.createDirectory(at: scratch.config, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: scratch.config.appendingPathComponent(SpendBudgetFile.fileName))
        try scratch.spend(outputTokens: 10_000_000, at: Self.now, id: "a")
        let gate = scratch.gate(now: Self.now)
        #expect(gate.stop() == nil)
        #expect(gate.today().budgetProblem != nil)
    }
}
