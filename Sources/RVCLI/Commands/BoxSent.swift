import Foundation
import RVDomain
import RVHistory

/// `rv box sent`: what an agent in this project's box sent out, at a
/// glance. Uploads to sites rv hasn't seen (with bytes), API calls by
/// service (with counts and refusals), pushes by repo and branch, and the
/// connections rv blocked. A pure function of the audit rows rv already
/// keeps (`egress.upload`, `secret.use`, `egress.denied`, `workspace.*`)
/// and the clock: nothing is resolved or sent, and no value is read (rows
/// carry secret names, never values).
enum BoxSentGlance {
    static let schema = "rv.box.sent.v1"
    /// How far back `rv box sent --all` reads.
    static let window: TimeInterval = 30 * 86_400

    enum Scope: String, Encodable, Equatable {
        case lastSession = "last-session"
        case all
    }

    struct Upload: Encodable, Equatable {
        var site: String
        /// The most rv counted for the site: at least this many bytes left.
        var bytes: Int?
        /// `passed`, `asked`, `allowed`, `refused` or `held`.
        var state: String
        var last: Date
    }

    struct Calls: Encodable, Equatable {
        /// The upstream host, or the key's name when the row has none.
        var service: String
        var calls: Int
        var refused: Int
        var failed: Int
        /// Key names, never values.
        var keys: [String]
        /// The last refusal's code (`outsideAllowRules`), when there was one.
        var lastRefusal: String?
        var last: Date
    }

    struct Push: Encodable, Equatable {
        var repository: String
        /// `refs/heads/main`, when rv's edge rules named it.
        var ref: String?
        /// `pushed`, `refused` or `failed`.
        var outcome: String
        /// Why it was refused or held, as rv recorded it.
        var reason: String?
        var time: Date
    }

    struct Blocked: Encodable, Equatable {
        var host: String
        var times: Int
        var last: Date
    }

    struct Report: Encodable, Equatable {
        var schema = BoxSentGlance.schema
        var project: String
        var scope: Scope
        /// Start of the window: the session's start, or 30 days back.
        var since: Date?
        var until: Date?
        var sessions: Int
        var uploads: [Upload]
        var calls: [Calls]
        var pushes: [Push]
        var blocked: [Blocked]
        /// Connections rv blocked while the session ran whose rows name no
        /// workspace (rv's denial log has none): they may be another box's.
        var blockedUntagged: [Blocked] = []
    }

    // MARK: Which rows

    /// One workspace session of the project: its id and when it ran.
    struct Session: Equatable {
        var id: String
        var start: Date
        var end: Date?
    }

    /// The project's sessions, oldest first, from `workspace.created` and
    /// `workspace.closed` rows.
    static func sessions(project: String, events: [AuditEvent]) -> [Session] {
        var out: [Session] = []
        var ends: [String: Date] = [:]
        for event in events where event.kind == .workspace("closed") {
            if let id = event.workspace?.lowercased() { ends[id] = event.time }
        }
        for event in events where event.kind == .workspace("created") && event.subject == project {
            guard let id = event.workspace?.lowercased() else { continue }
            out.append(Session(id: id, start: event.time, end: ends[id].flatMap { $0 >= event.time ? $0 : nil }))
        }
        return out.sorted { $0.start < $1.start }
    }

    /// Rows of `sessions`: those tagged with one of their ids. A row with
    /// no workspace is never credited to a session by its time, as another
    /// box may have run then: untagged egress denials (rv's denial log
    /// names no workspace) inside one of the windows come back apart, as
    /// `untagged`; other untagged rows (uploads and gateway calls from an
    /// older rv) are left out.
    static func rows(
        _ events: [AuditEvent], sessions: [Session], now: Date
    ) -> (tagged: [AuditEvent], untagged: [AuditEvent]) {
        let ids = Set(sessions.map(\.id))
        var tagged: [AuditEvent] = []
        var untagged: [AuditEvent] = []
        for event in events {
            if let workspace = event.workspace {
                if ids.contains(workspace.lowercased()) { tagged.append(event) }
            } else if event.kind == .egressDenied,
                sessions.contains(where: { event.time >= $0.start && event.time <= ($0.end ?? now) })
            {
                untagged.append(event)
            }
        }
        return (tagged, untagged)
    }

    // MARK: The report

    static func report(project: String, events: [AuditEvent], scope: Scope, now: Date) -> Report {
        let all = sessions(project: project, events: events)
        let chosen: [Session]
        switch scope {
        case .lastSession: chosen = all.last.map { [$0] } ?? []
        case .all: chosen = all.filter { ($0.end ?? now) >= now.addingTimeInterval(-window) }
        }
        let (picked, untagged) = rows(events, sessions: chosen, now: now)
        let since: Date? = scope == .all ? now.addingTimeInterval(-window) : chosen.first?.start
        return Report(
            project: project, scope: scope, since: since, until: scope == .all ? nil : chosen.first?.end,
            sessions: chosen.count, uploads: uploads(picked), calls: calls(picked), pushes: pushes(picked),
            blocked: blocked(picked), blockedUntagged: blocked(untagged))
    }

    static func uploads(_ events: [AuditEvent]) -> [Upload] {
        var bySite: [String: Upload] = [:]
        for event in events where event.kind == .egressUpload {
            let site = event.subject == "*" ? "all new sites" : event.subject
            let state: String =
                switch event.detail["stage"] {
                case "counting": "passed"
                case "asked", "askedAll": "asked"
                case "allowed": "allowed"
                case "refused": "refused"
                default: "held"
                }
            var row = bySite[site] ?? Upload(site: site, bytes: nil, state: state, last: event.time)
            if let bytes = event.detail["bytes"].flatMap(Int.init) { row.bytes = max(row.bytes ?? 0, bytes) }
            if event.time >= row.last {
                row.last = event.time
                row.state = state
            }
            bySite[site] = row
        }
        return bySite.values.sorted { ($0.last, $0.site) > ($1.last, $1.site) }
    }

    /// The gateway's finished requests (`event: request`), pushes left out.
    static func calls(_ events: [AuditEvent]) -> [Calls] {
        var byService: [String: Calls] = [:]
        for event in events where isRequest(event) && !isPush(event) {
            let service = event.detail["upstream"] ?? event.subject
            var row = byService[service]
                ?? Calls(service: service, calls: 0, refused: 0, failed: 0, keys: [], lastRefusal: nil, last: event.time)
            row.calls += 1
            if event.decision == .denied {
                row.refused += 1
                row.lastRefusal = event.detail["refusal"] ?? row.lastRefusal
            }
            if event.decision == .failed { row.failed += 1 }
            if !row.keys.contains(event.subject) { row.keys.append(event.subject) }
            row.last = max(row.last, event.time)
            byService[service] = row
        }
        return byService.values.map { row in
            var row = row
            row.keys.sort()
            return row
        }.sorted { ($0.last, $0.service) > ($1.last, $1.service) }
    }

    static func pushes(_ events: [AuditEvent]) -> [Push] {
        events.filter { isRequest($0) && isPush($0) }.map { event in
            let named = pushedRef(event.reason)
            let outcome = event.decision == .denied ? "refused" : event.decision == .failed ? "failed" : "pushed"
            return Push(
                repository: named?.repository ?? repository(path: event.detail["path"] ?? "") ?? "unknown",
                ref: named?.ref, outcome: outcome,
                reason: outcome == "pushed" ? nil : event.reason, time: event.time)
        }.sorted { $0.time > $1.time }
    }

    static func blocked(_ events: [AuditEvent]) -> [Blocked] {
        var byHost: [String: Blocked] = [:]
        for event in events where event.kind == .egressDenied {
            var row = byHost[event.subject] ?? Blocked(host: event.subject, times: 0, last: event.time)
            row.times += 1
            row.last = max(row.last, event.time)
            byHost[event.subject] = row
        }
        return byHost.values.sorted { ($0.last, $0.host) > ($1.last, $1.host) }
    }

    static func isRequest(_ event: AuditEvent) -> Bool {
        event.kind == .secretUse && event.detail["event"] == "request"
    }

    static func isPush(_ event: AuditEvent) -> Bool {
        var path = (event.detail["path"] ?? "").lowercased()
        while path.hasSuffix("/") { path.removeLast() }
        return path.hasSuffix("/git-receive-pack")
    }

    /// `owner/repo` from `.../owner/repo.git/git-receive-pack`.
    static func repository(path: String) -> String? {
        var parts = path.split(separator: "/").map(String.init)
        guard parts.last?.lowercased() == "git-receive-pack", parts.count >= 3 else { return nil }
        parts.removeLast()
        var name = parts.removeLast()
        if name.lowercased().hasSuffix(".git") { name.removeLast(4) }
        return "\(parts.removeLast())/\(name)"
    }

    /// The ref and repo in the edge rules' log (`edge pass: push update
    /// refs/heads/main in owner/repo a1b2c3d..e4f5a6b`) or ask text
    /// (`... push to main in owner/repo (...)`).
    static func pushedRef(_ reason: String?) -> (ref: String, repository: String)? {
        guard let reason else { return nil }
        let words = reason.split(separator: " ").map(String.init)
        for index in words.indices where words[index] == "push" && index + 4 < words.count {
            if ["create", "update", "delete"].contains(words[index + 1]), words[index + 3] == "in" {
                return (words[index + 2], words[index + 4])
            }
        }
        for index in words.indices where words[index] == "in" && index >= 1 && index + 1 < words.count {
            let before = words[index - 1]
            guard ["to", "creates", "deletes", "rewrites"].contains(index >= 2 ? words[index - 2] : "") else { continue }
            let repo = words[index + 1].trimmingCharacters(in: CharacterSet(charactersIn: "(),;"))
            return (before, repo)
        }
        return nil
    }

    // MARK: Text

    static func text(_ report: Report, timeZone: TimeZone = .current) -> String {
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = timeZone
        clock.dateFormat = "MMM d HH:mm"
        func when(_ date: Date) -> String { clock.string(from: date) }
        func field(_ text: String) -> String { DisplayedText.field(text) }
        func pad(_ text: String, _ width: Int) -> String {
            text.count >= width ? text + "  " : text + String(repeating: " ", count: width - text.count + 2)
        }

        var lines: [String] = []
        let scope: String =
            switch report.scope {
            case .lastSession: report.since.map { "last session, from \(when($0))" } ?? "last session"
            case .all: "\(report.sessions) session\(report.sessions == 1 ? "" : "s") in 30 days"
            }
        lines.append("What the box sent · \(field(report.project)) · \(scope)")
        guard report.sessions > 0 else {
            lines.append("")
            lines.append("No box session for this project in rv's audit trail yet.")
            return lines.joined(separator: "\n") + "\n"
        }
        let empty = report.uploads.isEmpty && report.calls.isEmpty && report.pushes.isEmpty && report.blocked.isEmpty
            && report.blockedUntagged.isEmpty
        if empty {
            lines.append("")
            lines.append("Nothing went out through rv's gateway or upload meter, and nothing was blocked.")
            return lines.joined(separator: "\n") + "\n"
        }
        if !report.uploads.isEmpty {
            lines.append("")
            lines.append("Uploads to new sites")
            let width = report.uploads.map { field($0.site).count }.max() ?? 0
            for row in report.uploads {
                let size = row.bytes.map { "≥ \(byteText($0))" } ?? "-"
                lines.append("  " + pad(field(row.site), width) + pad(size, 10) + pad(row.state, 8) + when(row.last))
            }
        }
        if !report.calls.isEmpty {
            lines.append("")
            lines.append("API calls")
            let width = report.calls.map { field($0.service).count }.max() ?? 0
            for row in report.calls {
                var count = "\(row.calls) call\(row.calls == 1 ? "" : "s")"
                if row.refused > 0 {
                    count += ", \(row.refused) refused" + (row.lastRefusal.map { " (\(field($0)))" } ?? "")
                }
                if row.failed > 0 { count += ", \(row.failed) failed" }
                let keys = row.keys.map(field).joined(separator: ", ")
                lines.append("  " + pad(field(row.service), width) + pad(count, 12) + pad(keys, 0) + when(row.last))
            }
        }
        if !report.pushes.isEmpty {
            lines.append("")
            lines.append("Pushes")
            let width = report.pushes.map { field($0.repository).count }.max() ?? 0
            for row in report.pushes {
                let ref = row.ref.map { field(shortRef($0)) } ?? "?"
                var line = "  " + pad(field(row.repository), width) + pad(ref, 0) + pad(row.outcome, 0) + when(row.time)
                if let reason = row.reason { line += "  " + field(String(reason.prefix(120))) }
                lines.append(line)
            }
        }
        if !report.blocked.isEmpty {
            lines.append("")
            lines.append("Blocked by rv")
            let width = report.blocked.map { field($0.host).count }.max() ?? 0
            for row in report.blocked {
                let times = "\(row.times) time\(row.times == 1 ? "" : "s")"
                lines.append("  " + pad(field(row.host), width) + pad(times, 8) + when(row.last))
            }
        }
        if !report.blockedUntagged.isEmpty {
            lines.append("")
            lines.append("Blocked by rv while it ran (may be another box: these rows name none)")
            let width = report.blockedUntagged.map { field($0.host).count }.max() ?? 0
            for row in report.blockedUntagged {
                let times = "\(row.times) time\(row.times == 1 ? "" : "s")"
                lines.append("  " + pad(field(row.host), width) + pad(times, 8) + when(row.last))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func shortRef(_ ref: String) -> String {
        ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
    }

    static func byteText(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return "\(bytes / 1024) KB" }
        return String(format: "%.1f MB", Double(bytes) / 1_048_576)
    }
}
