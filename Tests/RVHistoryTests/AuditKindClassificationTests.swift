import Foundation
import Testing
@testable import RVHistory

/// Pins the OCSF class, activity and denial reason code of every audit
/// kind, so a new kind or a reclassification shows up here.
@Suite("Audit kind classification")
struct AuditKindClassificationTests {
    struct Row: Sendable, CustomTestStringConvertible {
        var kind: AuditEventKind
        var classUID: Int
        var activityID: Int
        var code: String

        var testDescription: String { kind.rawValue }
    }

    static let rows: [Row] = [
        Row(kind: .commandDenied, classUID: 1007, activityID: 1, code: "rv.command.denied-rule"),
        Row(kind: .commandObserved, classUID: 1007, activityID: 1, code: "rv.command.observed-other"),
        Row(kind: .commandOverride, classUID: 6002, activityID: 99, code: "rv.denied-other"),
        Row(kind: .egressDenied, classUID: 4001, activityID: 5, code: "rv.egress.denied-other"),
        Row(kind: .egressObserved, classUID: 4001, activityID: 6, code: "rv.egress.observed-other"),
        Row(kind: .egressUpload, classUID: 6002, activityID: 99, code: "rv.denied-other"),
        Row(kind: .egressAllowed, classUID: 4001, activityID: 1, code: "rv.denied-other"),
        Row(kind: .admission, classUID: 6002, activityID: 99, code: "rv.admission.denied"),
        Row(kind: .runtimeSession, classUID: 6002, activityID: 99, code: "rv.denied-other"),
        Row(kind: .runtimeStarted, classUID: 6002, activityID: 3, code: "rv.denied-other"),
        Row(kind: .runtimeEnded, classUID: 6002, activityID: 4, code: "rv.denied-other"),
        Row(kind: .secretUse, classUID: 6003, activityID: 99, code: "rv.secret.refused-other"),
        Row(kind: .secretMisuse, classUID: 2004, activityID: 1, code: "rv.secret.refused-other"),
        Row(kind: .mcpCall, classUID: 6003, activityID: 99, code: "rv.mcp.call-denied-other"),
        Row(kind: .mcpApproval, classUID: 6003, activityID: 99, code: "rv.mcp.approval-denied-other"),
        Row(kind: .mcpToolChanged, classUID: 6002, activityID: 99, code: "rv.denied-other"),
        Row(kind: .mcpHostsUngoverned, classUID: 6002, activityID: 99, code: "rv.denied-other"),
        Row(kind: .policyChanged, classUID: 5019, activityID: 1, code: "rv.denied-other"),
        Row(kind: .policyManaged, classUID: 5019, activityID: 1, code: "rv.denied-other"),
        Row(kind: .configChanged, classUID: 5019, activityID: 1, code: "rv.denied-other"),
        Row(kind: .ownerAction, classUID: 6002, activityID: 99, code: "rv.owner.refused"),
        Row(kind: .approvalStep, classUID: 6002, activityID: 99, code: "rv.denied-other"),
        Row(kind: .auditGap, classUID: 6002, activityID: 99, code: "rv.denied-other"),
        Row(kind: .workspace("created"), classUID: 6002, activityID: 99, code: "rv.denied-other"),
        Row(kind: .agent("established"), classUID: 6002, activityID: 99, code: "rv.agent.refused"),
        Row(kind: AuditEventKind(rawValue: "future.kind"), classUID: 6002, activityID: 99, code: "rv.denied-other"),
        Row(kind: AuditEventKind(rawValue: "agent"), classUID: 6002, activityID: 99, code: "rv.agent.refused"),
    ]

    @Test(arguments: Self.rows)
    func classAndCode(row: Row) {
        let event = AuditOCSFSamples.event(row.kind, .denied, "x")
        let object = AuditOCSF.object(event, hostName: "h")
        #expect(object["class_uid"] as? Int == row.classUID)
        #expect(object["activity_id"] as? Int == row.activityID)
        #expect(AuditReasonCode(event)?.rawValue == row.code)
    }

    @Test func everyFixedKindHasARow() {
        let pinned = Set(Self.rows.map(\.kind))
        for kind in AuditEventKind.allCases {
            #expect(pinned.contains(kind), "no classification row for \(kind.rawValue)")
        }
    }
}
