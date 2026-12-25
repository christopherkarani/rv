import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVPolicy

/// Writes each step of a launch or action approval to `audit.jsonl` as one
/// `approval.step` row: ids, digests and outcomes, never a command or its
/// arguments. A step is a record, not a gate: a row that cannot be written
/// is reported in rvd's log and the approval goes on.
struct ApprovalStepAudit: Sendable {
    let directory: URL
    /// In order, and off the actors that report the steps.
    private let queue = DispatchQueue(label: "dev.rv.approval-steps", qos: .userInitiated)

    init(home: HomeDirectory) {
        directory = RVPolicyPaths.configDirectory(home: home)
    }

    /// rvd's two approval services, each step recorded. No home: no log to
    /// write to.
    static func services(
        hosts: LiveWorkspaceHostRegistry, home: HomeDirectory?
    ) -> (launches: WorkspaceOperatorCeremonyService, actions: ActionApprovalCeremonyService) {
        guard let home else {
            return (WorkspaceOperatorCeremonyService(hosts: hosts), ActionApprovalCeremonyService(hosts: hosts))
        }
        let steps = ApprovalStepAudit(home: home)
        return (
            WorkspaceOperatorCeremonyService(
                hosts: hosts,
                authorizer: WorkspaceOperatorAuthorizer(audit: { steps.record($0) }),
                audit: { steps.record($0) }),
            ActionApprovalCeremonyService(
                hosts: hosts,
                authorizer: ActionApprovalAuthorizer(audit: { steps.record($0) }),
                audit: { steps.record($0) })
        )
    }

    func record(_ step: WorkspaceOperatorCeremonyAuditEvent) {
        write(
            "launch", step.kind.rawValue, at: step.wall, outcome: step.outcome,
            workspace: step.workspaceSessionID, runtime: step.runtimeSessionID,
            ids: [
                "operation": step.operationID, "launchHost": step.hostID, "generation": step.generation,
                "prepared": step.preparedID, "agentInstance": step.agentInstanceID,
            ],
            words: ["intentDigest": step.intentDigestHex, "operationKind": step.operationKind])
    }

    func record(_ step: WorkspaceOperatorAuthorizationAuditEvent) {
        write(
            "launch", step.kind.rawValue, at: step.wall, outcome: step.outcome,
            workspace: step.workspace.rawValue, runtime: nil,
            ids: [
                "operation": step.operationID.rawValue, "launchHost": step.host.rawValue,
                "generation": step.generation.rawValue, "prepared": step.preparedLaunch.rawValue,
            ],
            words: [
                "intentDigest": step.intentDigestHex, "operationKind": step.operationKind.wireName,
                "authentication": step.actor?.mechanism.rawValue,
            ])
    }

    func record(_ step: ActionApprovalCeremonyAuditEvent) {
        write(
            "action", step.kind.rawValue, at: step.wall, outcome: step.outcome, principal: step.principal,
            ids: ["approval": step.approvalID, "continuation": step.continuationID],
            words: ["actionDigest": step.actionDigestHex])
    }

    func record(_ step: ActionApprovalAuditEvent) {
        write(
            "action", step.kind.rawValue, at: step.wall, outcome: step.outcome, principal: step.principal,
            ids: ["approval": step.approvalID.rawValue, "continuation": step.continuationID.rawValue],
            words: ["actionDigest": step.actionDigestHex, "authentication": step.actor?.mechanism.rawValue])
    }

    private func write(
        _ what: String, _ kind: String, at wall: Date, outcome: String, principal: ActionApprovalPrincipal?,
        ids: [String: UUID?], words: [String: String?]
    ) {
        var ids = ids
        ids["agentInstance"] = principal?.instanceID.rawValue
        ids["launchHost"] = principal?.hostID.rawValue
        ids["generation"] = principal?.hostGeneration.rawValue
        write(
            what, kind, at: wall, outcome: outcome, workspace: principal?.workspaceSessionID.rawValue,
            runtime: principal?.runtimeSessionID.rawValue, ids: ids, words: words)
    }

    private func write(
        _ what: String, _ kind: String, at wall: Date, outcome: String, workspace: UUID?, runtime: UUID?,
        ids: [String: UUID?], words: [String: String?]
    ) {
        var detail = ids.compactMapValues { $0?.uuidString }
        detail.merge(words.compactMapValues(\.self)) { id, _ in id }
        detail["outcome"] = outcome
        let event = AuditEvent(
            time: wall, kind: .approvalStep, decision: .info, subject: what + "." + kind,
            workspace: workspace?.uuidString, runtime: runtime?.uuidString,
            source: AuditLedger.Source.audit.rawValue, detail: detail)
        let directory = directory
        queue.async {
            guard AuditLog.append(event, configDirectory: directory) == false else { return }
            AuditDropLog.shared.report(
                .approvalStep, file: AuditLog.fileURL(configDirectory: directory),
                consequence: "one step of an approval is not on record")
        }
    }
}
