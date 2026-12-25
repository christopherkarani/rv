#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import ArgumentParser
import Foundation
import RVDomain
import RVEgress
import RVFileStore
import RVHistory
import RVIsolation
import RVMCP
import RVPolicy
import Synchronization

/// Coalesces egress-denial audit: every refused CONNECT used to be one
/// fsync'd audit append, so any local process that found the proxy port
/// could force unbounded audit growth. One denial per (server, host, port,
/// reason) is audited per minute; repeats are counted into the next entry.
/// Past ``maximumSites`` names in a minute, every new one shares one entry.
enum DenialAudit {
    static let maximumSites = 512

    private typealias Site = (last: Date, suppressed: Int)

    /// The repeats counted since `site` was last audited, or nil when this
    /// one falls within the minute.
    private static func due(_ site: inout Site?, at now: Date) -> Int? {
        if let seen = site, now.timeIntervalSince(seen.last) < 60 {
            site = (seen.last, seen.suppressed + 1)
            return nil
        }
        let count = site?.suppressed ?? 0
        site = (now, 0)
        return count
    }

    static func forwarder(configDirectory: URL) -> @Sendable (String, EgressProxyDenial) -> Void {
        let state = Mutex<(sites: [String: Site], overflow: Site?)>(([:], nil))
        return { server, denial in
            let key = "\(server)\u{0}\(denial.host)\u{0}\(denial.port)\u{0}\(denial.reason.rawValue)"
            let now = denial.recordedAt
            let (suppressed, shared): (Int?, Bool) = state.withLock { state in
                // Host is attacker-chosen: bound the table or it grows with
                // distinct names for the life of the serve process.
                if state.sites[key] == nil, state.sites.count >= maximumSites {
                    state.sites = state.sites.filter { now.timeIntervalSince($0.value.last) < 60 }
                    if state.sites.count >= maximumSites { return (due(&state.overflow, at: now), true) }
                }
                return (due(&state.sites[key], at: now), false)
            }
            guard let suppressed else { return }
            var detail = ["server": server]
            if suppressed > 0 { detail["suppressed"] = "\(suppressed)" }
            // One row stands for every site past the bound, not only its subject.
            if shared { detail["sites"] = "over \(maximumSites) in a minute" }
            MCPRun.auditOrLog(
                AuditEvent(
                    time: denial.recordedAt, kind: .egressDenied, decision: .denied,
                    subject: "\(denial.host):\(denial.port)",
                    reason: denial.reason.rawValue, source: "rv mcp serve", detail: detail),
                configDirectory: configDirectory)
        }
    }

    /// Audit passes each server may make per minute. Past it the proxy
    /// denies `denied-policy` (audited like any denial, through
    /// `forwarder`), so audit passes are budgeted.
    static let observedPerMinute = 60

    /// Audit-mode passes (`sandbox.enforcement: audit`). Each one let a
    /// request out, so each is its own fsync'd `egress.observed` event,
    /// written after the SNI check and before the dial. It means "admitted
    /// past the host list"; a following `egress.denied` for the same host
    /// (dial filter, DNS) means the request still failed. Returns false (the
    /// proxy denies) when the append fails or the server's per-minute budget
    /// is spent. Only the caged server holding the proxy credential reaches
    /// this path.
    static func observed(
        configDirectory: URL, perMinute budget: Int = observedPerMinute
    ) -> @Sendable (String, EgressProxyDenial) -> Bool {
        let windows = Mutex<[String: (start: Date, count: Int)]>([:])
        return { server, wouldBe in
            let admitted = windows.withLock { table -> Bool in
                let now = wouldBe.recordedAt
                if let window = table[server], now.timeIntervalSince(window.start) < 60 {
                    guard window.count < budget else { return false }
                    table[server] = (window.start, window.count + 1)
                    return true
                }
                // Server names come from mcp.json, but keep the table bounded.
                if table[server] == nil, table.count >= 512 {
                    table = table.filter { now.timeIntervalSince($0.value.start) < 60 }
                    if table.count >= 512 { return false }
                }
                table[server] = (now, 1)
                return budget > 0
            }
            guard admitted else { return false }
            return AuditLog.append(
                AuditEvent(
                    time: wouldBe.recordedAt, kind: .egressObserved, decision: .info,
                    subject: "\(wouldBe.host):\(wouldBe.port)", reason: wouldBe.reason.rawValue, source: "rv mcp serve",
                    detail: [
                        "server": server, "rule": "sandbox.hosts", "enforcement": "audit", "would_be": "deny",
                        "because": "\(wouldBe.host) is not in \(server) sandbox.hosts",
                    ]),
                configDirectory: configDirectory)
        }
    }
}
