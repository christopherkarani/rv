import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVIsolationCore

/// The upload meter's lines, also as audit rows (`egress.upload`), so
/// `rv box sent` can show what a box uploaded to sites rv hasn't seen. A
/// row names the site and a byte count: never a path, header or content.
/// It carries the workspace session whose boxes the meter counts, so a
/// row is never credited to another box by its time.
extension ProjectUploadMeter.Line {
    func auditEvent(time: Date, workspace: String? = nil) -> AuditEvent {
        let (site, decision, stage, bytes, reason): (String, AuditDecision, String, Int?, String?) =
            switch self {
            case .counting(let host, let total): (host, .info, "counting", total, nil)
            case .asked(let host, let total): (host, .pending, "asked", total, nil)
            case .askedAll(let host, let total): (host, .pending, "askedAll", total, nil)
            case .allowed(let host): (host, .allowed, "allowed", nil, nil)
            case .refused(let host): (host, .denied, "refused", nil, nil)
            case .unavailable(let host): (host, .denied, "unavailable", nil, "no one to ask")
            }
        var detail = ["stage": stage]
        if let bytes { detail["bytes"] = String(bytes) }
        return AuditEvent(
            time: time, kind: .egressUpload, decision: decision, subject: site, reason: reason, workspace: workspace,
            source: "upload-meter", detail: detail)
    }
}

extension ProjectUploadMeter {
    /// The production log for `workspace`'s meter: stderr as before, and
    /// the audit trail, each row tagged with the workspace. A row that
    /// cannot be written changes nothing: the meter decides alone.
    package static func stderrAndAudit(workspace: String) -> @Sendable (Line) -> Void {
        { line in
            StderrWriter.write(Data((line.text + "\n").utf8))
            guard let home = HomeDirectory.processValidatedHome(),
                let directory = HomeDirectory.configRoot(for: home)
            else { return }
            _ = AuditLog.append(line.auditEvent(time: Date(), workspace: workspace), configDirectory: directory)
        }
    }
}
