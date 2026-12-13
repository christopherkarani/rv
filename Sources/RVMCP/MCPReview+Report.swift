import Foundation
import RVDomain
import RVIsolation

/// The text `rv mcp list`, `check` and `pending` print, from a report.
extension MCPReview {
    /// Audit mode is the owner's choice, so it warns instead of failing check.
    public static func sandboxAuditLines(_ report: MCPInventoryReport) -> [String] {
        let active = report.sandboxAudit.map {
            "warning: \(reviewField($0)) sandbox.hosts is in audit mode: other hosts are allowed and logged"
                + " (`rv audit tail --kind egress.observed`)"
        }
        let ignored = report.sandboxAuditIgnored.map {
            "note: \(reviewField($0)) asks for sandbox audit mode, but organization policy or an untrusted mcp.json"
                + " keeps it off; sandbox.hosts is enforced"
        }
        return active + ignored
    }

    public static func listText(_ report: MCPInventoryReport, home: URL) -> String {
        var lines = [
            "rv mcp.json: \(report.servers) gateway servers, \(report.direct) direct, \(report.blocked) blocked"
        ]
        if report.rows.isEmpty { lines.append("no MCP servers found in any host configuration") }
        var currentFile: String?
        let shownNames = report.rows.map { reviewField($0.name) }
        let width = min(28, shownNames.map(\.count).max() ?? 0)
        for row in report.rows {
            let file = "\(reviewField(row.host)) (\(row.scope == "user" ? "user" : "project"), \(reviewField(abbreviate(row.configPath, home: home))))"
            if file != currentFile {
                lines.append("")
                lines.append(file)
                currentFile = file
            }
            let name = reviewField(row.name)
            let padded = name.padding(toLength: max(width, name.count), withPad: " ", startingAt: 0)
            let status = reviewField(row.status).padding(toLength: 10, withPad: " ", startingAt: 0)
            lines.append("  \(padded)  \(status)  \(reviewField(row.command))")
            if let reason = row.offReason {
                lines.append("  " + String(repeating: " ", count: max(width, name.count)) + "  ✕ " + reviewField(reason))
            }
            var details: [String] = []
            if row.environmentNames.isEmpty == false { details.append("env " + capped(row.environmentNames.map(reviewField))) }
            if row.headerNames.isEmpty == false { details.append("headers " + row.headerNames.map(reviewField).joined(separator: ", ")) }
            if row.plaintextCredentials.isEmpty == false {
                details.append("plaintext credential: " + row.plaintextCredentials.map(reviewField).joined(separator: ", "))
            }
            if details.isEmpty == false {
                lines.append("  " + String(repeating: " ", count: max(width, row.name.count)) + "  " + details.joined(separator: " · "))
            }
        }
        lines.append("")
        lines.append(summary(report))
        lines += problemLines(report, home: home)
        if let problem = report.integrityProblem { lines.append("warning: " + reviewField(problem)) }
        lines += sandboxAuditLines(report)
        lines += nextLines(report)
        return lines.joined(separator: "\n") + "\n"
    }

    /// The fix for every `off` row, once each, last so it is ready to copy.
    public static func nextLines(_ report: MCPInventoryReport) -> [String] {
        var seen = Set<String>()
        return report.rows.compactMap(\.next).filter { seen.insert($0).inserted }.map { "→ " + reviewField($0) }
    }

    public static func checkText(_ report: MCPInventoryReport, home: URL) -> String {
        var lines: [String] = []
        if report.passes {
            lines.append("ok: every MCP server is governed by rv, allowed direct, or disabled (\(report.rows.count) checked)")
        } else {
            if let problem = report.integrityProblem {
                lines.append("untrusted  " + reviewField(problem))
                lines.append("  Fix: run `rv mcp trust`; it shows every server, host and range before you sign")
            }
            for row in report.failing {
                let status = MCPEntryStatus(rawValue: row.status)
                lines.append(
                    "\(reviewField(row.status))  \(reviewField(row.name))  \(reviewField(row.host)) \(reviewField(abbreviate(row.configPath, home: home)))")
                if let reason = row.offReason {
                    lines.append("  ✕ " + reviewField(reason))
                } else if let status {
                    lines.append("  \(status.explanation)")
                }
                if let status, let fix = fixLine(status: status, row: row) { lines.append(fix) }
            }
            lines += problemLines(report, home: home)
            lines.append(summary(report))
        }
        let leaks = report.rows.filter { $0.plaintextCredentials.isEmpty == false }
        if leaks.isEmpty == false {
            lines.append(
                "warning: \(leaks.count) host entr\(leaks.count == 1 ? "y holds" : "ies hold") plaintext credentials ("
                    + leaks.map { reviewField($0.name) }.joined(separator: ", ") + "); `rv mcp import` moves them into rv secrets")
        }
        lines += sandboxAuditLines(report)
        lines += nextLines(report)
        return lines.joined(separator: "\n") + "\n"
    }

    /// The exact next command for a failing row. Names and hosts go through
    /// the same review escaping as the rest of the output, so a hostile
    /// server name cannot redraw the terminal or forge the suggestion.
    public static func fixLine(status: MCPEntryStatus, row: MCPInventoryReport.Row) -> String? {
        let host = reviewField(row.host)
        let name = shellQuotedReviewFields([row.name])
        switch status {
        case .bypass, .unreviewed:
            return "  Fix: `rv mcp add \(host) --server \(name)`"
        case .dangling:
            return "  Fix: `rv mcp setup --host \(host) --server \(name) --undo`, or define \(name) in mcp.json"
        case .blocked:
            return "  Fix: remove \(name) from \"blocked\" in mcp.json to review it"
        case .off:
            // Its fix is a `→` line at the end (`nextLines`).
            return nil
        case .governed, .direct, .disabled:
            return nil
        }
    }

    public static func summary(_ report: MCPInventoryReport) -> String {
        let order: [MCPEntryStatus] = [.governed, .off, .direct, .bypass, .unreviewed, .blocked, .dangling, .disabled]
        let counts = order.compactMap { status -> String? in
            let count = report.rows.filter { $0.status == status.rawValue }.count
            return count == 0 ? nil : "\(count) \(status.rawValue)"
        }
        let files = Set(report.rows.map(\.configPath)).count
        let entries = report.rows.count == 1 ? "1 host entry" : "\(report.rows.count) host entries"
        return "\(entries) in \(files) file\(files == 1 ? "" : "s")" + (counts.isEmpty ? "" : ": " + counts.joined(separator: ", "))
    }

    public static func problemLines(_ report: MCPInventoryReport, home: URL) -> [String] {
        report.problems.map {
            "problem: \(reviewField(abbreviate($0.path, home: home))): \(reviewField($0.message))"
        }
    }

    public static func pendingText(_ rows: [MCPPendingRow], ownerAuthMethod: String) -> String {
        guard rows.isEmpty == false else { return "no MCP tool calls are waiting for approval\n" }
        let formatter = ISO8601DateFormatter()
        let lines = rows.map { row in
            let keys: String
            if row.argumentKeysBound == false {
                keys = "arguments changed outside rv"
            } else if row.argumentKeys.isEmpty {
                keys = "no arguments"
            } else {
                keys = "arguments " + displayedArgumentKeys(row.argumentKeys)
            }
            return "\(reviewField(row.id))  \(reviewField(row.server)) \(reviewField(row.tool))  \(keys)  \(formatter.string(from: row.requestedAt))"
        }
        return (lines + [
            "approve in your own terminal with `rv mcp approve <id>` (once) or `--always`; refuse with `rv mcp deny <id>`",
            "approving needs you present: \(ownerAuthMethod). A pseudo-terminal cannot approve",
            "the confirmation code is in the terminal where the agent runs; an agent retry keeps the same code",
        ])
            .joined(separator: "\n") + "\n"
    }
}
