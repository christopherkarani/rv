import Foundation
import Testing
@testable import RVHistory

@Suite("AuditEventKind")
struct AuditEventKindTests {
    @Test(arguments: AuditEventKind.Fixed.allCases)
    func fixedKindRoundTrips(fixed: AuditEventKind.Fixed) {
        let kind = AuditEventKind(rawValue: fixed.rawValue)
        #expect(kind == .fixed(fixed))
        guard case .fixed(let parsed) = kind else {
            Issue.record("\(fixed.rawValue) parsed as \(kind)")
            return
        }
        #expect(parsed == fixed)
        #expect(kind.rawValue == fixed.rawValue)
    }

    @Test func familiesAndUnknownKindsParse() {
        guard case .workspace("created") = AuditEventKind(rawValue: "workspace.created") else {
            Issue.record("workspace.created is not .workspace(\"created\")")
            return
        }
        guard case .agent("x") = AuditEventKind(rawValue: "agent.x") else {
            Issue.record("agent.x is not .agent(\"x\")")
            return
        }
        guard case .unrecognized("future.kind") = AuditEventKind(rawValue: "future.kind") else {
            Issue.record("future.kind is not .unrecognized")
            return
        }
        #expect(AuditEventKind.workspace("created").rawValue == "workspace.created")
        #expect(AuditEventKind.agent("x").rawValue == "agent.x")
        #expect(AuditEventKind.unrecognized("future.kind").rawValue == "future.kind")
    }

    /// Equality and hashing go by the raw string, however the value was built.
    @Test func equalityAndHashAreByRawValue() {
        let handBuilt = AuditEventKind.unrecognized("command.denied")
        #expect(handBuilt == .commandDenied)
        #expect(handBuilt.hashValue == AuditEventKind.commandDenied.hashValue)
        #expect(Set([handBuilt, .commandDenied]).count == 1)
        #expect(AuditEventKind.unrecognized("workspace.created") == .workspace("created"))
    }

    @Test func allCasesIsEveryFixedKind() {
        #expect(AuditEventKind.allCases == AuditEventKind.Fixed.allCases.map(AuditEventKind.fixed))
        #expect(AuditEventKind.allCases.count == 21)
    }

    /// The ledger's encoding (`AuditLog.append`): a kind is its raw string.
    @Test(arguments: [
        AuditEventKind.commandDenied, .mcpToolChanged, .auditGap, .workspace("created"), .agent("established"),
        AuditEventKind(rawValue: "future.kind"),
    ])
    func ledgerBytesAreTheRawString(kind: AuditEventKind) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let event = AuditOCSFSamples.event(kind, .denied, "x")
        let line = try #require(String(data: try encoder.encode(event), encoding: .utf8))
        #expect(line == #"{"decision":"denied","detail":{},"kind":""# + kind.rawValue
            + #"","schema":"rv.audit.v1","source":"audit.jsonl","subject":"x","time":"2026-10-12T17:38:20Z"}"#)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(AuditEvent.self, from: Data(line.utf8))
        #expect(decoded.kind == kind)
        #expect(decoded.kind.rawValue == kind.rawValue)
    }
}
