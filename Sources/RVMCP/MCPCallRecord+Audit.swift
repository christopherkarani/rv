import Foundation
import RVDomain
import RVHistory

extension MCPCallRecord {
    /// Bounds on what one `mcp.call` event carries from the client.
    public static let maximumAuditedKeys = 64
    public static let maximumAuditedKeyBytes = 256
    public static let maximumAuditedSubjectBytes = 512
    public static let maximumAuditedReasonBytes = 1024

    /// The unified `mcp.call` audit event. An `ask` call that was granted is
    /// `allowed`, even if it then failed; one still waiting on an approval is
    /// `pending`; one refused, by the user or by rv, is `denied`.
    public func auditEvent(time: Date = Date()) -> AuditEvent {
        let audited: AuditDecision
        switch decision {
        case .allow: audited = .allowed
        case .deny: audited = .denied
        case .ask:
            switch outcome {
            case .ran, .interrupted, .forwarding: audited = .allowed
            case .awaiting: audited = .pending
            case .declined, .notRun: audited = .denied
            }
        }
        // The client chooses the tool name and the argument names, so both
        // are bounded: one call is one audit line of bounded size.
        let keys = argumentKeys.prefix(Self.maximumAuditedKeys).map { Self.bounded($0, Self.maximumAuditedKeyBytes) }
        var detail = [
            "server": Self.bounded(server, Self.maximumAuditedSubjectBytes),
            "tool": Self.bounded(tool, Self.maximumAuditedSubjectBytes),
            "policy": decision.rawValue,
            "argumentKeys": keys.joined(separator: ","),
            "isError": isError ? "true" : "false",
        ]
        if keys != Array(argumentKeys) { detail["argumentKeysTruncated"] = "true" }
        if let approvalID { detail["approval"] = Self.bounded(approvalID, Self.maximumAuditedKeyBytes) }
        if let approvedVia { detail["approvedVia"] = approvedVia.rawValue }
        if let durationMilliseconds { detail["durationMs"] = String(durationMilliseconds) }
        if case .forwarding = outcome { detail["stage"] = "forward" }
        return AuditEvent(
            time: time, kind: .mcpCall, decision: audited,
            subject: Self.bounded("\(server)/\(tool)", Self.maximumAuditedSubjectBytes),
            reason: reason.map { Self.bounded($0, Self.maximumAuditedReasonBytes) },
            agent: client, source: "mcp-gateway", detail: detail)
    }

    /// The longest prefix of whole scalars that fits in `bytes` UTF-8 bytes.
    static func bounded(_ text: String, _ bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        var kept = String.UnicodeScalarView()
        var used = 0
        for scalar in text.unicodeScalars {
            let size = String(scalar).utf8.count
            guard used + size <= bytes else { break }
            kept.append(scalar)
            used += size
        }
        return String(kept)
    }
}
