import Foundation
import RVDomain
import Testing
@testable import RVHistory

/// The lean mark (`lean`) on a would-stop the short stop list let run:
/// written only when true, read only on observed rows, and the old bytes
/// of every other row are unchanged.
@Suite("Lean cut records")
struct LeanCutRecordTests {
    static let at = Date(timeIntervalSince1970: 1_700_000_000)

    static func row(observed: Bool, lean: Bool) -> DenialLedgerRecord {
        DenialLedgerRecord(
            timestamp: at, host: .hook(.codex), tool: .bash,
            ruleID: RuleID(pack: PackID(unchecked: "builtin.action"), pattern: "out-of-repo-write"),
            category: .pack(PackID(unchecked: "builtin.action")), path: "", observed: observed, lean: lean)
    }

    static func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    @Test("ledger: lean is written only on an observed lean row, and round-trips")
    func ledgerCodec() throws {
        let lean = try Self.json(Self.row(observed: true, lean: true))
        #expect(lean.contains(#""lean":true"#))
        #expect(try Self.json(Self.row(observed: true, lean: false)).contains("lean") == false)
        #expect(try Self.json(Self.row(observed: false, lean: true)).contains("lean") == false)
        let decoded = try JSONDecoder().decode(DenialLedgerRecord.self, from: Data(lean.utf8))
        #expect(decoded.lean && decoded.observed)
        // A stop never reads as lean, whatever the bytes say.
        let forged = Data(#"{"category":"builtin.action","host":"codex","lean":true,"path":"","rule_id":"builtin.action:out-of-repo-write","timestamp":0,"tool":"Bash"}"#.utf8)
        #expect((try? JSONDecoder().decode(DenialLedgerRecord.self, from: forged))?.lean != true)
    }

    @Test("decision note: lean is written only when true")
    func wouldBeCodec() throws {
        let plain = DecisionWouldBe(verdict: .denied, rule: "core.git:reset-hard")
        #expect(try Self.json(plain).contains("lean") == false)
        #expect(plain.isLeanCut == false)
        let cut = DecisionWouldBe(verdict: .denied, rule: "builtin.action:out-of-repo-write", lean: true)
        let text = try Self.json(cut)
        #expect(text.contains(#""lean":true"#))
        #expect(try JSONDecoder().decode(DecisionWouldBe.self, from: Data(text.utf8)).isLeanCut)
    }

    @Test("audit: only a command.observed marked lean is a lean cut")
    func auditMark() {
        let mark = [AuditEventKind.leanDetailKey: "true"]
        #expect(AuditEvent(time: Self.at, kind: .commandObserved, decision: .info, subject: "x:y", source: "audit", detail: mark).isLeanCut)
        #expect(AuditEvent(time: Self.at, kind: .commandObserved, decision: .info, subject: "x:y", source: "audit").isLeanCut == false)
        #expect(AuditEvent(time: Self.at, kind: .commandDenied, decision: .denied, subject: "x:y", source: "audit", detail: mark).isLeanCut == false)
    }
}
