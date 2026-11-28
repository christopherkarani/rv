import Foundation
import Testing
import RVDomain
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
}
