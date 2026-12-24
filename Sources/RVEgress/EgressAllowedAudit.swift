import Dispatch
import Foundation
import RVPolicy
import RVHistory
import Synchronization

/// The first allowed call per site, as an audit row (`egress.allowed`), so
/// `rv term` can show which sites a run reached. One proxy serves one
/// runtime, so one instance of this belongs to one proxy: the first time
/// that runtime's connection to an external host is dialed, one row is
/// written; later calls to the same host write nothing. A row names the
/// host and port: never a path, header or body.
///
/// The row is written off the serve thread, on one serial queue, so a slow
/// or failing write never delays or refuses the connection; a row that
/// cannot be written is lost, and the connection is unaffected. Memory is
/// bounded: past `limit` distinct hosts nothing more is recorded.
package final class EgressAllowedAudit: Sendable {
    static let source = "egress-proxy"
    package static let defaultLimit = 4096
    private static let writes = DispatchQueue(label: "rv.egress.allowed", qos: .utility)

    let workspace: String?
    let runtime: String?
    let limit: Int
    private let write: @Sendable (AuditEvent) -> Void
    private let seen = Mutex<Set<String>>([])

    package init(
        workspace: String?, runtime: String?, limit: Int = EgressAllowedAudit.defaultLimit,
        write: @escaping @Sendable (AuditEvent) -> Void = EgressAllowedAudit.productionWrite
    ) {
        self.workspace = workspace
        self.runtime = runtime
        self.limit = limit
        self.write = write
    }

    /// Notes one dialed external connection. True when this call is the
    /// host's first and its row was queued.
    @discardableResult
    func note(host: String, port: Int, at time: Date = Date()) -> Bool {
        let key = host.lowercased()
        let first = seen.withLock { seen -> Bool in
            guard seen.contains(key) == false, seen.count < limit else { return false }
            seen.insert(key)
            return true
        }
        guard first else { return false }
        let event = AuditEvent(
            time: time, kind: .egressAllowed, decision: .allowed, subject: key, workspace: workspace,
            runtime: runtime, source: Self.source, detail: ["port": String(port)])
        let write = self.write
        Self.writes.async { write(event) }
        return true
    }

    /// The audit trail under this process's config directory; a row that
    /// cannot be written changes nothing.
    package static let productionWrite: @Sendable (AuditEvent) -> Void = { event in
        guard let directory = HomeDirectory.processConfigDirectory() else { return }
        _ = AuditLog.append(event, configDirectory: directory)
    }
}
