import Foundation
import RVDomain
import RVFileStore
import RVHistory

/// What the last `rv audit forward` passes to one destination did, kept
/// beside its cursor (`audit-forward/<key>.status.json`, owner-only). The
/// scheduled forward writes it; `rv connect status` reads it. It holds no
/// header, no token and no event: a URL, times, counts and the last error.
struct AuditForwardStatus: Codable, Equatable, Sendable {
    var destination: String
    /// The last pass, whatever it did.
    var lastAttemptAt: Date
    /// The last pass that reached the end of the trail (every batch got a 2xx).
    var lastSuccessAt: Date?
    /// The last pass that sent at least one event, and how many.
    var lastSentAt: Date?
    var lastSentEvents: Int?
    /// The last failure, kept until a later pass succeeds.
    var lastError: String?
    var lastErrorAt: Date?

    static func url(_ configDirectory: URL, destination: URL) -> URL {
        let cursor = AuditForwardRun.cursorURL(configDirectory, destination: destination)
        return cursor.deletingPathExtension().appendingPathExtension("status.json")
    }

    /// `previous` updated with one pass that sent `sent` events and ended in `result`.
    static func recording(
        _ previous: AuditForwardStatus?, destination: URL, sent: Int, result: Result<String, CommandFailure>, at now: Date
    ) -> AuditForwardStatus {
        var next = previous ?? AuditForwardStatus(destination: destination.absoluteString, lastAttemptAt: now)
        next.destination = destination.absoluteString
        next.lastAttemptAt = now
        if sent > 0 {
            next.lastSentAt = now
            next.lastSentEvents = sent
        }
        switch result {
        case .success:
            next.lastSuccessAt = now
            next.lastError = nil
            next.lastErrorAt = nil
        case .failure(let failure):
            next.lastError = failure.message
            next.lastErrorAt = now
        }
        return next
    }

    static func load(_ url: URL) -> AuditForwardStatus? {
        guard case .success(let data?) = OwnerOnlyFile.read(url, maximumBytes: 64 * 1024) else { return nil }
        return try? decoder.decode(AuditForwardStatus.self, from: data)
    }

    func save(to url: URL) -> Bool {
        guard let data = try? Self.encoder.encode(self) else { return false }
        return OwnerOnlyFile.write(data, to: url)
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// Events the audit trail holds that a destination has not received yet.
struct AuditForwardBacklog: Equatable, Sendable {
    /// Counted up to `limit`; `capped` when there are more.
    var waiting: Int
    var capped: Bool
    /// When the oldest waiting event happened.
    var oldest: Date?

    static let limit = 10_000

    /// Reads the ledger after `destination`'s cursor. Read-only: the cursor is not moved.
    static func read(configDirectory: URL, destination: URL) -> AuditForwardBacklog? {
        let cursor: AuditCursor
        switch AuditForwardRun.loadCursor(AuditForwardRun.cursorURL(configDirectory, destination: destination)) {
        case .failure: return nil
        case .success(let loaded): cursor = loaded ?? AuditCursor()
        }
        let (events, _) = AuditLedger(configDirectory: configDirectory).events(after: cursor, limit: limit + 1)
        return AuditForwardBacklog(
            waiting: min(events.count, limit), capped: events.count > limit, oldest: events.map(\.time).min())
    }
}

extension AuditForwardRun {
    /// A pass that stopped before sending (its headers did not resolve):
    /// recorded as an error, so `rv connect status` shows why nothing goes out.
    static func recordFailure(_ message: String, destination: URL, configDirectory: URL, now: Date = Date()) {
        let file = AuditForwardStatus.url(configDirectory, destination: destination)
        _ = AuditForwardStatus.recording(
            AuditForwardStatus.load(file), destination: destination, sent: 0,
            result: .failure(CommandFailure(message)), at: now
        ).save(to: file)
    }
}
