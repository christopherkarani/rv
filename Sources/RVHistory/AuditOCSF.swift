import Foundation
import RVDomain

/// Best-effort OCSF 1.3.0 mapping of `rv.audit.v1` events. rv fields with no
/// OCSF home go under `unmapped`, so nothing is lost.
public enum AuditOCSF {
    public static let version = "1.3.0"

    struct Class {
        var uid: Int
        var name: String
        var category: Int
        var categoryName: String
        var activity: Int
        var activityName: String
        /// OCSF profiles whose attributes the event uses (`metadata.profiles`):
        /// `host` for `device` and `actor`, `security_control` for `action`
        /// and `disposition` on the classes 1.3.0 applies it to.
        var profiles: [String]
    }

    static let hostProfiles = ["host"]
    static let securityControlProfiles = ["host", "security_control"]

    public static func object(_ event: AuditEvent, hostName: String) -> [String: Any] {
        let mapped = mappedClass(event)
        let (statusID, status) = self.status(event.decision)
        let (dispositionID, disposition) = self.disposition(event.decision)
        let (severityID, severity) = event.kind == .secretMisuse ? (4, "High") : self.severity(event.decision)
        var object: [String: Any] = [
            "class_uid": mapped.uid,
            "class_name": mapped.name,
            "category_uid": mapped.category,
            "category_name": mapped.categoryName,
            "activity_id": mapped.activity,
            "activity_name": mapped.activityName,
            "type_uid": mapped.uid * 100 + mapped.activity,
            "type_name": "\(mapped.name): \(mapped.activityName)",
            "time": Int64((event.time.timeIntervalSince1970 * 1_000).rounded()),
            "severity_id": severityID,
            "severity": severity,
            "status_id": statusID,
            "status": status,
            "disposition_id": dispositionID,
            "disposition": disposition,
            "action_id": event.decision == .denied ? 2 : event.decision == .allowed ? 1 : 0,
            "action": event.decision == .denied ? "Denied" : event.decision == .allowed ? "Allowed" : "Unknown",
            "message": "rv \(event.kind.rawValue) \(event.subject): \(event.decision.rawValue)"
                + (event.reason.map { " (\($0))" } ?? ""),
            "metadata": [
                "version": version,
                "profiles": mapped.profiles,
                "uid": uid(event),
                "log_name": event.source,
                "product": ["name": "rv", "vendor_name": "rv", "version": ProductVersion.semver],
            ] as [String: Any],
            "device": ["hostname": hostName, "type_id": 0],
        ]
        var actorObject: [String: Any]? = event.agent.map { ["app_name": $0] }
        // API and Process Activity require an actor; rv may not know the agent.
        if actorObject == nil, mapped.uid == 6003 || mapped.uid == 1007 { actorObject = ["app_name": "unknown"] }
        // The agent run (a runtime, else a hook session; the hook session
        // also stays in `rv_detail`) and the Agent Instance rv minted for it.
        if let run = event.agentRun {
            var session: [String: Any] = ["uid": run]
            if let hookSession = event.detail["session"], hookSession != run { session["uid_alt"] = hookSession }
            actorObject = (actorObject ?? [:]).merging(["session": session]) { $1 }
        }
        if let instance = event.agentInstance {
            actorObject = (actorObject ?? [:]).merging(["app_uid": instance]) { $1 }
        }
        if let actorObject { object["actor"] = actorObject }
        if let code = AuditReasonCode(event) { object["status_code"] = code.rawValue }
        switch mapped.uid {
        case 6003:
            let parts = event.subject.split(separator: "/", maxSplits: 1).map(String.init)
            object["api"] = [
                "operation": event.detail["tool"] ?? (parts.count == 2 ? parts[1] : event.kind.rawValue),
                "service": ["name": event.detail["server"] ?? (parts.count == 2 ? parts[0] : "rv.secrets")],
            ] as [String: Any]
            object["src_endpoint"] = ["hostname": hostName]
        case 4001:
            let pieces = event.subject.split(separator: ":")
            var endpoint: [String: Any] = ["hostname": pieces.first.map(String.init) ?? event.subject]
            if pieces.count == 2, let port = Int(pieces[1]) { endpoint["port"] = port }
            // `egress.allowed` names the host alone and keeps its port in `detail`.
            if pieces.count == 1, let port = event.detail["port"].flatMap(Int.init) { endpoint["port"] = port }
            object["dst_endpoint"] = endpoint
            object["src_endpoint"] = ["hostname": hostName]
        case 1007:
            // OCSF needs a process uid or pid. A denied command never ran,
            // so it has no pid: the event's own uid stands in.
            object["process"] = ["name": event.detail["tool"] ?? "command", "uid": uid(event)]
        case 5019:
            // Device Config State Change: the gate itself changed. A change
            // is neither "Enabled" nor "Disabled" as a whole, so `state` is
            // Other with rv's own label; `status_detail` keeps a failed write
            // apart from a bundle that failed verification.
            object["state_id"] = 99
            object["state"] = event.detail["change"] ?? event.detail["new"] ?? "changed"
            if let reason = event.reason { object["status_detail"] = reason }
        case 2004:
            object["is_alert"] = true
            object["finding_info"] = [
                "uid": "rv.secret.misuse",
                "title": "Secret placeholder used against its policy",
                "types": [event.detail["refusal"] ?? "unknown"],
            ] as [String: Any]
        default:
            object["app"] = ["name": "rv", "vendor_name": "rv", "version": ProductVersion.semver]
        }
        var unmapped: [String: Any] = ["rv_kind": event.kind.rawValue, "rv_subject": event.subject]
        if let reason = event.reason { unmapped["rv_reason"] = reason }
        if let workspace = event.workspace { unmapped["rv_workspace"] = workspace }
        if let runtime = event.runtime { unmapped["rv_runtime"] = runtime }
        if let run = event.agentRun { unmapped["rv_agent_run"] = run }
        if let instance = event.agentInstance { unmapped["rv_agent_instance"] = instance }
        if event.detail.isEmpty == false { unmapped["rv_detail"] = event.detail }
        if let prev = event.prev { unmapped["rv_prev"] = prev }
        if let head = event.chainHead { unmapped["rv_chain_head"] = head }
        object["unmapped"] = unmapped
        return object
    }

    public static func jsonLine(_ event: AuditEvent, hostName: String) -> String? {
        let object = object(event, hostName: hostName)
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return nil
        }
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        return DisplayedText.escapeJSONScalars(text)
    }

    /// Stable id so a SIEM can drop the duplicates at-least-once delivery may send.
    public static func uid(_ event: AuditEvent) -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        let bytes = (try? encoder.encode(event)).map(Array.init) ?? Array(event.subject.utf8)
        return String(RVDigest.sha256Hex(bytes).prefix(32))
    }

    static func mappedClass(_ event: AuditEvent) -> Class {
        let lifecycle = Class(uid: 6002, name: "Application Lifecycle", category: 6, categoryName: "Application Activity", activity: 99, activityName: "Other", profiles: hostProfiles)
        switch event.kind {
        case .fixed(let fixed):
            switch fixed {
            case .mcpCall, .mcpApproval, .secretUse:
                return Class(uid: 6003, name: "API Activity", category: 6, categoryName: "Application Activity", activity: 99, activityName: "Other", profiles: hostProfiles)
            case .secretMisuse:
                return Class(uid: 2004, name: "Detection Finding", category: 2, categoryName: "Findings", activity: 1, activityName: "Create", profiles: securityControlProfiles)
            case .policyChanged, .policyManaged, .configChanged:
                return Class(uid: 5019, name: "Device Config State Change", category: 5, categoryName: "Discovery", activity: 1, activityName: "Log", profiles: hostProfiles)
            case .egressDenied:
                return Class(uid: 4001, name: "Network Activity", category: 4, categoryName: "Network Activity", activity: 5, activityName: "Refuse", profiles: securityControlProfiles)
            case .egressObserved:
                return Class(uid: 4001, name: "Network Activity", category: 4, categoryName: "Network Activity", activity: 6, activityName: "Traffic", profiles: securityControlProfiles)
            case .egressAllowed:
                return Class(uid: 4001, name: "Network Activity", category: 4, categoryName: "Network Activity", activity: 1, activityName: "Open", profiles: securityControlProfiles)
            case .commandDenied, .commandObserved:
                return Class(uid: 1007, name: "Process Activity", category: 1, categoryName: "System Activity", activity: 1, activityName: "Launch", profiles: securityControlProfiles)
            case .runtimeStarted:
                return Class(uid: 6002, name: lifecycle.name, category: 6, categoryName: lifecycle.categoryName, activity: 3, activityName: "Start", profiles: hostProfiles)
            case .runtimeEnded:
                return Class(uid: 6002, name: lifecycle.name, category: 6, categoryName: lifecycle.categoryName, activity: 4, activityName: "Stop", profiles: hostProfiles)
            // Today's classification (the old fallthrough), not a reviewed choice.
            case .commandOverride, .egressUpload, .admission, .runtimeSession, .mcpToolChanged, .mcpHostsUngoverned,
                 .ownerAction, .approvalStep, .auditGap:
                return lifecycle
            }
        case .workspace, .agent, .unrecognized:
            return lifecycle
        }
    }

    static func status(_ decision: AuditDecision) -> (Int, String) {
        switch decision {
        case .allowed, .info: (1, "Success")
        case .denied, .failed: (2, "Failure")
        case .pending: (99, "Pending")
        }
    }

    static func disposition(_ decision: AuditDecision) -> (Int, String) {
        switch decision {
        case .allowed: (1, "Allowed")
        case .denied: (2, "Blocked")
        case .pending: (14, "Delayed")
        case .failed: (27, "Error")
        case .info: (17, "Logged")
        }
    }

    static func severity(_ decision: AuditDecision) -> (Int, String) {
        switch decision {
        case .allowed, .info: (1, "Informational")
        case .pending: (2, "Low")
        case .denied, .failed: (3, "Medium")
        }
    }
}
