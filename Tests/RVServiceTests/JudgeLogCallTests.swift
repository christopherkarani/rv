import Foundation
import Testing
import RVDomain
import RVHistory
import RVPolicy
@testable import RVService

/// A judge-log row names its hook call (`call`), so `rv tune` can pair it
/// with the decision-log row that has the redacted command. The row
/// itself still carries no command text.
struct JudgeLogCallTests {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)

    private static func row() -> GatedEffect.JudgeLogRow {
        GatedEffect.JudgeLogRow(
            at: start, guardMode: .enforce, engine: .ft, hash: "h",
            subject: .wouldBe(.deny, rule: JudgeRule.block.ruleID.rawValue), note: "shadow", isPeek: false, score: nil)
    }

    @Test func aRowBuiltInsideAHookCallNamesIt() throws {
        let call = DecisionCall()
        let inside = DecisionCall.$current.withValue(call) { Self.row() }
        #expect(inside.call == call.id)
        #expect(Self.row().call == nil)

        let root = try isolatedHomeDirectory()
        let home = try #require(HomeDirectory(validating: root.path))
        #expect(JudgeRuntime.appendLog(inside, home: home))
        #expect(JudgeRuntime.appendLog(Self.row(), home: home))
        let file = RVPolicyPaths.configDirectory(home: home).appendingPathComponent("judge-log.jsonl")
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines[0].contains(#""call":"\#(call.id)""#))
        #expect(lines[1].contains(#""call""#) == false)
    }

    /// The row is built inside `JudgeOffload.run`, on a Dispatch thread
    /// where task-locals bound by the hook point are not visible: the
    /// offload must carry the call over, or no production row is tagged.
    @Test func anObserveApplyRowBuiltOffThePoolNamesTheCall() async throws {
        let home = try guardHome(mode: "observe")
        defer { remove(home) }
        let call = DecisionCall()
        let result = await DecisionCall.$current.withValue(call) {
            await GatedEvaluate().apply(
                command: ShellCommand(rawValue: "rm -rf ~/Documents"), cwd: nil, home: home,
                grants: EphemeralAllowOnceTable(), now: Self.start, allowlist: { .empty },
                host: .hook(.claude)
            )
        }
        #expect(result.decision == .allow)
        let rows = try judgeLog(home)
        #expect(rows.count == 1)
        #expect(rows.first?["call"] as? String == call.id)
    }

    /// A scored judge row (what `rv tune` shows as risk), through the apply
    /// door with the judge offloaded, carries the bound call id; without a
    /// bound call it carries none.
    @Test func aScoredApplyRowNamesTheCall() async throws {
        let home = try guardHome(mode: nil)
        defer { remove(home) }
        let door = GatedEvaluate(
            EvaluateSession(),
            judge: EffectFixedJudge(run: .verdict(try effectVerdict(choice: "review", risk: 0.74)))
        )
        let inputs = EvaluationInputs(
            guardMode: .enforce,
            judge: JudgeSelection(engine: .ft, bundle: URL(fileURLWithPath: "/nonexistent/rv-fake-bundle"), shadow: false),
            store: .gather(home: home, cwd: nil)
        )
        let request = EvaluationRequest(
            command: ShellCommand(rawValue: "python3 deploy.py --prod"), enabledPacks: dayOnePackIDs)
        func apply() async -> EvaluationResult {
            await door.gated(
                .apply, request, cwd: nil, home: home,
                grants: EphemeralAllowOnceTable(), now: Self.start,
                allowlist: { .empty }, host: .hook(.claude), tool: .bash, inputs: inputs
            )
        }
        let call = DecisionCall()
        let tagged = await DecisionCall.$current.withValue(call) { await apply() }
        guard case .deny = tagged.decision else {
            Issue.record("judge review must deny, got \(tagged.decision)")
            return
        }
        _ = await apply()
        let rows = try judgeLog(home)
        #expect(rows.count == 2)
        #expect(rows.first?["risk"] as? Double == 0.74)
        #expect(rows.first?["call"] as? String == call.id)
        #expect(rows.last?["call"] == nil)
    }
}
