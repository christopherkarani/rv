import Foundation
import Testing
@testable import RVIsolation

/// `rv opencode`'s receipt on the way home: the box's newest OpenCode run,
/// read through the holder as untrusted text.
@Suite("OpenCode run receipt")
struct OpenCodeRunReceiptTests {
    static let summary = [
        "start\t" + #"{"type":"start","host":"opencode","wall":"linux","sessionID":"ses_1","time":"2026-12-11T10:00:00.000Z"}"#,
        "turns\t5",
        "usage\t" + #"{"type":"usage","model":"anthropic/claude-sonnet-4.5","cost":0.41,"tokens":{"input":1000,"output":200,"reasoning":0,"cache":{"read":37000,"write":0}},"sessionID":"ses_1"}"#,
    ].joined(separator: "\n")

    @Test func readsTheSummaryTheHolderSends() throws {
        let receipt = try #require(OpenCodeRunReceipt.parse(Self.summary))
        #expect(receipt.turns == 5)
        #expect(receipt.cost == 0.41)
        #expect(receipt.tokens == 38_200)
        #expect(receipt.model == "claude-sonnet-4.5")
        #expect(receipt.startedAt == Date(timeIntervalSince1970: 1_796_983_200))
        #expect(receipt.isFrom(launchAt: Date(timeIntervalSince1970: 1_796_983_200 + 60)))
        #expect(receipt.isFrom(launchAt: Date(timeIntervalSince1970: 1_796_983_200 + 3600)) == false, "an older run")
    }

    @Test func nothingWithoutAStartRow() {
        #expect(OpenCodeRunReceipt.parse("") == nil)
        #expect(OpenCodeRunReceipt.parse("turns\t3\n") == nil)
        #expect(OpenCodeRunReceipt.parse("start\tnot json\n") == nil)
    }

    @Test func untrustedFieldsAreLeftOut() throws {
        let text = [
            "start\t" + #"{"type":"start"}"#,
            "turns\t-4",
            "usage\t" + #"{"type":"usage","model":"evil\u001b[2J/name","cost":-1,"tokens":{"input":"lots"}}"#,
        ].joined(separator: "\n")
        let receipt = try #require(OpenCodeRunReceipt.parse(text))
        #expect(receipt.turns == nil)
        #expect(receipt.cost == nil)
        #expect(receipt.tokens == nil)
        #expect(receipt.model == "name")
        #expect(OpenCodeRunReceipt.modelName("a\u{1b}[2J") == nil)
        #expect(receipt.isFrom(launchAt: Date()) == false, "no start time: not this launch's")
    }

    @Test func theRunsVerbIsAFixedReadOnlyScript() {
        #expect(BoxTurnVerb.requested("runs") == .runs)
        let argv = BoxTurnVerb.runs.guestArguments(seat: "codex-1")
        #expect(argv.first == "/bin/sh")
        #expect(argv.count == 3)
        #expect(argv[2].contains("/rv/project/.rv-runs/opencode-*.jsonl"))
        #expect(BoxTurnVerb.receiptsDirectory == BoxOpenCodeHome.guestReceipts)
        #expect(argv[2].contains("rm ") == false)
        #expect(argv[2].contains("undo") == false)
    }
}
