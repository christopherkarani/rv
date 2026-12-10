import Foundation
import RVDomain
import RVHistory
import RVPolicy

/// The upload meter's lines, also as audit rows (`egress.upload`), so
/// `rv box sent` can show what a box uploaded to sites rv hasn't seen. A
/// row names the site and a byte count: never a path, header or content.
extension ProjectUploadMeter.Line {
    func auditEvent(time: Date) -> AuditEvent {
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
            time: time, kind: .egressUpload, decision: decision, subject: site, reason: reason,
            source: "upload-meter", detail: detail)
    }
}

extension ProjectUploadMeter {
    /// The production log: stderr as before, and the audit trail. A row
    /// that cannot be written changes nothing: the meter decides alone.
    static let stderrAndAudit: @Sendable (Line) -> Void = { line in
        StderrWriter.write(Data((line.text + "\n").utf8))
        guard let home = HomeDirectory.processValidatedHome(),
            let directory = HomeDirectory.configRoot(for: home)
        else { return }
        _ = AuditLog.append(line.auditEvent(time: Date()), configDirectory: directory)
    }
}
