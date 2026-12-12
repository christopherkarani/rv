import Foundation
import RVDomain
import RVEngine
import RVFileStore
import RVHistory
import RVHooks
import RVPolicy

extension HookLocalSpool.Audit {
    /// The fields `GatedEvaluate.auditDenial` writes for `row`, never the
    /// command text: the path is redacted against home, as in the chain,
    /// and left out when empty or past `HookLocalSpool.maxPathBytes`.
    init(_ row: GatedEffect.DenialRow, home: HomeDirectory) {
        let path = DenialPathRedaction.redact(row.path, home: home)
        self.init(
            kind: (row.observed ? AuditEventKind.commandObserved : .commandDenied).rawValue,
            rule: row.ruleID.rawValue,
            host: row.host.rawValue,
            tool: row.tool.rawValue,
            category: row.category.rawValue,
            path: path.isEmpty || path.utf8.count > HookLocalSpool.maxPathBytes ? nil : path,
            wouldBe: row.observed ? row.wouldBe.rawValue : nil,
            at: row.at.timeIntervalSince1970,
            lean: row.observed && row.lean ? true : nil)
    }
}
