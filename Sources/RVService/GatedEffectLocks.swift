import Foundation
import RVDomain
import RVHistory
import RVPolicy

/// Bounded lock waits for the rows rvd writes after a decision
/// (`GatedEvaluate.perform`).
///
/// Every row on the hook path waits a bounded time for a lock another
/// process holds (a stopped `rv` CLI, a hook-local evaluator, a hung
/// network disk), with non-blocking attempts against one deadline:
/// - `audit.jsonl` (the chain): `AuditLog.defaultLockTimeout`. A deny
///   stays a deny when its chained row cannot land, and an override whose
///   row cannot land turns back into a deny (`unrecordedOverride`): a
///   timeout never lets a command through.
/// - `judge-log.jsonl`, the decision log: their own 200 ms bounds.
/// - The denial ledger (`blocks.jsonl`) and `exemption-drops.jsonl`:
///   `rowLockTimeout` here. Both are best-effort views beside the chain;
///   a row past the wait is dropped and the drop is named in `rvd.log`
///   (`AuditDropLog`), and the verdict stands.
///
/// The hook-local evaluator keeps its own tighter deadlines
/// (`GatedEvaluate.performBounded`).
extension GatedEvaluate {
    /// How long rvd waits for the denial ledger's or the exemption log's
    /// lock before it drops the row. Both rewrite their file under the
    /// lock now and then (pruning), so this allows a little more than an
    /// append-only log's 200 ms.
    static let rowLockTimeout: Duration = .milliseconds(500)

    /// The denial-ledger row, waiting at most `rowLockTimeout`. A dropped
    /// row is reported; the verdict stands either way.
    static func recordLedgerRow(
        _ row: GatedEffect.DenialRow, home: HomeDirectory,
        wait: AuditLog.LockWait = AuditLog.LockWait(timeout: rowLockTimeout),
        dropLog: AuditDropLog = .shared
    ) {
        guard recordDenial(row, home: home, wait: wait) == false else { return }
        dropLog.report(
            .denialLedger,
            file: DenialLedger(configDirectory: RVPolicyPaths.configDirectory(home: home)).fileURL,
            consequence: "the \(row.observed ? "observed stop" : "stop") by \(row.ruleID.rawValue) is missing from `rv blocks`")
    }

    /// The exemption-drop row, waiting at most `rowLockTimeout`. A dropped
    /// row is reported; the effective allow-paths stand either way.
    static func recordExemptionAudit(
        _ audit: GatedEffect.ExemptionAudit, home: HomeDirectory,
        wait: AuditLog.LockWait = AuditLog.LockWait(timeout: rowLockTimeout),
        dropLog: AuditDropLog = .shared
    ) {
        guard auditDroppedRepoLiterals(
            audit.dropped, home: home, workspace: audit.workspace, now: audit.at, wait: wait) == false
        else { return }
        dropLog.report(
            .exemptionDrops, file: exemptionDropsFileURL(home: home),
            consequence: "the repo exemptions dropped for this check are not on record")
    }
}
