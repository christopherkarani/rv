import Foundation
import RVDomain
import RVFileStore

/// What `rv connect` set up, kept as `audit-forward/console.json`
/// (owner-only). No token: that lives in the secret store as
/// `RV_CONSOLE_TOKEN`, named by the forward header.
struct ConsoleConnection: Codable, Equatable, Sendable {
    var console: String
    var ingest: String
    var organization: String
    var device: String
    var connectedAt: Date
    var tokenSecret: String

    static func url(_ configDirectory: URL) -> URL {
        AuditForwardRun.stateDirectory(configDirectory).appendingPathComponent("console.json")
    }

    static func load(_ configDirectory: URL) -> ConsoleConnection? {
        guard case .success(let data?) = OwnerOnlyFile.read(url(configDirectory), maximumBytes: 64 * 1024) else { return nil }
        return try? AuditForwardStatus.decoder.decode(ConsoleConnection.self, from: data)
    }

    func save(_ configDirectory: URL) -> Bool {
        guard let data = try? AuditForwardStatus.encoder.encode(self) else { return false }
        return OwnerOnlyFile.write(data, to: Self.url(configDirectory))
    }
}

/// `rv connect status` (and its alias `rv audit forward status`, which
/// `CommandAlias.expanded` in main.swift rewrites before parsing): is this
/// machine still sending, how far behind is it, and what went wrong last.
/// Read-only: it reads `audit-forward/` and the audit trail, never the
/// token, never the network, and never moves a cursor.
struct ConnectStatusReport: Equatable, Sendable {
    struct Destination: Equatable, Sendable {
        var url: String
        var status: AuditForwardStatus?
        var backlog: AuditForwardBacklog?
    }

    var connection: ConsoleConnection?
    var destinations: [Destination]
    /// Whether the forward's LaunchAgent (macOS) or systemd timer (Linux) is
    /// installed; nil on Linux without the timer, where cron may run it,
    /// which rv cannot see.
    var scheduled: Bool?

    /// Gathers the report from `configDirectory`. With a console connection
    /// it shows that destination; otherwise every destination
    /// `rv audit forward` has a status for.
    static func read(configDirectory: URL, scheduled: Bool?) -> ConnectStatusReport {
        let connection = ConsoleConnection.load(configDirectory)
        var urls: [String] = connection.map { [$0.ingest] } ?? []
        if connection == nil {
            let state = AuditForwardRun.stateDirectory(configDirectory)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: state.path)) ?? []
            urls = names.filter { $0.hasSuffix(".status.json") }.sorted()
                .compactMap { AuditForwardStatus.load(state.appendingPathComponent($0))?.destination }
        }
        let destinations = urls.map { text -> Destination in
            guard let url = URL(string: text) else { return Destination(url: text) }
            return Destination(
                url: text,
                status: AuditForwardStatus.load(AuditForwardStatus.url(configDirectory, destination: url)),
                backlog: AuditForwardBacklog.read(configDirectory: configDirectory, destination: url))
        }
        return ConnectStatusReport(connection: connection, destinations: destinations, scheduled: scheduled)
    }

    var isConnected: Bool { connection != nil || destinations.isEmpty == false }
}

extension ConnectStatusReport {
    private typealias Glyph = CommandVocabulary.Glyph

    /// Lag past this is a problem: two missed five-minute runs.
    static let lagWarning: TimeInterval = 2 * TimeInterval(AuditForwardInstall.interval)

    func text(now: Date) -> String {
        let connect = CommandVocabulary.Command.connect.invocation
        guard isConnected else {
            return "\(Glyph.rv.rawValue) Not connected to a console\n  \(Glyph.next.rawValue) \(connect)   link this machine with a code\n"
        }
        var lines: [String] = []
        if let connection {
            let host = ConnectRun.Console.parse(connection.console).map(\.shownHost).get(or: connection.console)
            lines.append("\(Glyph.rv.rawValue) Connected to \(DisplayedText.field(connection.organization)) as \(DisplayedText.field(connection.device)) · \(DisplayedText.field(host))")
        }
        var trouble = false
        for destination in destinations {
            if connection == nil { lines.append("\(Glyph.rv.rawValue) Forwarding to \(DisplayedText.field(destination.url))") }
            lines.append(sentLine(destination.status, now: now))
            let (lag, late) = lagLine(destination.backlog, now: now)
            lines.append(lag)
            if let error = destination.status?.lastError, let at = destination.status?.lastErrorAt {
                lines.append("  \(Glyph.stopped.rawValue) last error \(Self.ago(at, now: now)): \(DisplayedText.field(error))")
                trouble = true
            } else {
                lines.append("  \(Glyph.done.rawValue) no errors")
            }
            trouble = trouble || late
        }
        if scheduled == false {
            lines.append("  \(Glyph.stopped.rawValue) not scheduled: the forward LaunchAgent is missing")
            trouble = true
        }
        if trouble, connection != nil {
            lines.append("  \(Glyph.next.rawValue) \(connect)   sign this machine in again")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func sentLine(_ status: AuditForwardStatus?, now: Date) -> String {
        guard let status else { return "  last sent never: no forward has run yet" }
        guard let sentAt = status.lastSentAt else {
            return "  last sent never; last checked \(Self.ago(status.lastAttemptAt, now: now))"
        }
        let count = status.lastSentEvents.map { " (\($0) event\($0 == 1 ? "" : "s"))" } ?? ""
        return "  \(Glyph.done.rawValue) last sent \(Self.ago(sentAt, now: now))\(count)"
    }

    private func lagLine(_ backlog: AuditForwardBacklog?, now: Date) -> (String, Bool) {
        guard let backlog else { return ("  lag unknown: the forward cursor cannot be read", true) }
        guard backlog.waiting > 0 else { return ("  \(Glyph.done.rawValue) lag none, nothing waiting", false) }
        let count = "\(backlog.waiting)\(backlog.capped ? "+" : "") event\(backlog.waiting == 1 && !backlog.capped ? "" : "s") waiting"
        let oldest = backlog.oldest.map { ", oldest \(Self.ago($0, now: now))" } ?? ""
        let late = backlog.oldest.map { now.timeIntervalSince($0) > Self.lagWarning } ?? false
        return ("  \(late ? Glyph.stopped.rawValue : Glyph.done.rawValue) lag \(count)\(oldest)", late)
    }

    static func ago(_ date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        switch seconds {
        case ..<60: return "just now"
        case ..<3600: return "\(seconds / 60) min ago"
        case ..<86_400: return "\(seconds / 3600) h ago"
        default: return "\(seconds / 86_400) d ago"
        }
    }

    /// `rv.connect.status.v1` for `--json`.
    struct Robot: Encodable, Equatable {
        struct Destination: Encodable, Equatable {
            var url: String
            var lastSentAt: Date?
            var lastSentEvents: Int?
            var lastSuccessAt: Date?
            var lastAttemptAt: Date?
            var waiting: Int?
            var waitingCapped: Bool?
            var oldestWaitingAt: Date?
            var lastError: String?
            var lastErrorAt: Date?
        }

        var schema = "rv.connect.status.v1"
        var connected: Bool
        var console: String?
        var organization: String?
        var device: String?
        var scheduled: Bool?
        var destinations: [Destination]
    }

    var robot: Robot {
        Robot(
            connected: isConnected, console: connection?.console, organization: connection?.organization,
            device: connection?.device, scheduled: scheduled,
            destinations: destinations.map {
                Robot.Destination(
                    url: $0.url, lastSentAt: $0.status?.lastSentAt, lastSentEvents: $0.status?.lastSentEvents,
                    lastSuccessAt: $0.status?.lastSuccessAt, lastAttemptAt: $0.status?.lastAttemptAt,
                    waiting: $0.backlog?.waiting, waitingCapped: $0.backlog?.capped, oldestWaitingAt: $0.backlog?.oldest,
                    lastError: $0.status?.lastError, lastErrorAt: $0.status?.lastErrorAt)
            })
    }
}

private extension Result {
    func get(or fallback: Success) -> Success {
        (try? get()) ?? fallback
    }
}
