import Foundation
import RVDomain
import RVFileStore

/// Durable pending-approval source of truth. Survives process restart.
public actor PendingApprovalStore: PendingApprovalCoordinating {
    nonisolated public let baseDirectory: URL

    private let store: FileLockedJSONLStore<PendingApprovalRecord>
    private let reasons: FileLockedJSONLStore<RejectionReasonRecord>
    private var subscribers: [UUID: AsyncStream<PendingApprovalEvent>.Continuation] = [:]

    /// The longest wait for the ledger's (or the reasons file's) lock
    /// another process holds; past it the call throws `lockFailed` (store
    /// unavailable, fail closed). This actor runs on the cooperative pool
    /// and rvd records a host ask here on the hook path, so a lock held by
    /// a stopped process holds a pool thread (sleeping between non-blocking
    /// tries) for at most this long, never indefinitely.
    nonisolated static let lockTimeout: Duration = .seconds(2)

    public init(baseDirectory: URL) {
        self.baseDirectory = baseDirectory
        self.store = FileLockedJSONLStore(
            fileURL: RVPolicyPaths.pendingApprovalsFile(inConfigDir: baseDirectory),
            lockURL: RVPolicyPaths.pendingApprovalsLockFile(inConfigDir: baseDirectory),
            directoryURL: baseDirectory
        )
        self.reasons = FileLockedJSONLStore(
            fileURL: Self.rejectionReasonsFile(inConfigDir: baseDirectory),
            lockURL: Self.rejectionReasonsLockFile(inConfigDir: baseDirectory),
            directoryURL: baseDirectory
        )
    }

    nonisolated public static func makeLive(home: HomeDirectory) -> PendingApprovalStore {
        PendingApprovalStore(baseDirectory: RVPolicyPaths.configDirectory(home: home))
    }

    nonisolated public static func makeID() -> ApprovalID {
        ApprovalID(rawValue: UUID().uuidString)
    }

    public func create(_ request: PendingApprovalRequest, now: Date) async throws(PendingApprovalError) -> PendingApproval {
        try mutate(now: now) { records throws(PendingApprovalError) in
            let (record, next) = try PendingApprovalLedger.create(
                records: records,
                request: request,
                now: now
            )
            return Mutation(record: record, records: next, event: .created(record))
        }
    }

    public func list(now: Date) async throws(PendingApprovalError) -> [PendingApproval] {
        let swept = try persistSweep(now: now)
        return PendingApprovalLedger.awaitingHuman(swept, now: now)
    }

    public func load(id: ApprovalID, now: Date) async throws(PendingApprovalError) -> PendingApproval {
        try mutate(now: now) { records throws(PendingApprovalError) in
            let (record, next) = try PendingApprovalLedger.record(in: records, id: id, now: now)
            return Mutation(record: record, records: next, event: nil)
        }
    }

    /// The requests awaiting a human `now`, read without the lock and
    /// without writing: the sweep is applied in memory only. For a viewer
    /// (`rv term`) that must never change rvd's ledger. A torn or
    /// unreadable file reads as no requests.
    nonisolated public func awaitingSnapshot(now: Date) -> [PendingApproval] {
        let records = store.load().filter { $0.schemaVersion == 1 }.map(\.approval)
        return PendingApprovalLedger.awaitingHuman(records, now: now)
    }

    /// Every row after the timeout sweep, terminal rows included: one
    /// consistent snapshot read under the store lock. Review displays
    /// derive from it so what is shown and what is bound agree.
    public func records(now: Date) async throws(PendingApprovalError) -> [PendingApproval] {
        try persistSweep(now: now)
    }

    /// `resolve`, but only while `stillHolds` is true for the swept
    /// ledger. The check runs inside the same file lock as the write, so
    /// no other resolve can land between check and write. Returns nil and
    /// writes nothing when the check fails.
    ///
    /// The ledger's own refusals come first, so `stillHolds` judges only a
    /// readable ledger in which the row still awaits: an unreadable file
    /// throws `encodeFailed` (never an empty ledger), and an unknown,
    /// resolved, expired or timed-out row throws its usual error.
    public func resolve(
        id: ApprovalID,
        decision: ApprovalDecision,
        fingerprint: ActionFingerprint,
        identity: ApprovalIdentity,
        now: Date,
        onlyIf stillHolds: @Sendable ([PendingApproval]) -> Bool
    ) async throws(PendingApprovalError) -> PendingApproval? {
        let outcome: (PendingApproval, [PendingApprovalEvent])?
        do {
            outcome = try withFileLock {
                let loaded = try loadRecords()
                let (record, next) = try PendingApprovalLedger.resolve(
                    records: loaded,
                    id: id,
                    decision: decision,
                    fingerprint: fingerprint,
                    identity: identity,
                    now: now
                )
                guard stillHolds(PendingApprovalLedger.sweep(loaded, now: now)) else { return nil }
                let saved = try writeRecords(next)
                let stored = Self.row(record, in: saved)
                return (stored, timeoutEvents(before: loaded, after: saved) + [.resolved(stored)])
            }
        } catch let error as PendingApprovalError {
            throw error
        } catch {
            throw PendingApprovalError.lockFailed
        }
        guard let outcome else { return nil }
        publish(outcome.1)
        return outcome.0
    }

    /// Record a human decision exactly once. Unbound: network (egress)
    /// approvals must use `resolve(…, onlyIf:)` with their review token
    /// (`EgressReview`), so an approval cannot apply against grant state
    /// the owner never saw.
    public func resolve(
        id: ApprovalID,
        decision: ApprovalDecision,
        fingerprint: ActionFingerprint,
        identity: ApprovalIdentity,
        now: Date
    ) async throws(PendingApprovalError) -> PendingApproval {
        try mutate(now: now) { records throws(PendingApprovalError) in
            let (record, next) = try PendingApprovalLedger.resolve(
                records: records,
                id: id,
                decision: decision,
                fingerprint: fingerprint,
                identity: identity,
                now: now
            )
            return Mutation(record: record, records: next, event: .resolved(record))
        }
    }

    /// Resolve with a human-supplied reason. Phase 4: every rejection
    /// carries its reason; approvals carry none (a reason on an approval
    /// is a caller error, not an annotation).
    ///
    /// The reason is validated before the resolve CAS, and recorded after
    /// it wins: a lost CAS records nothing, and a won CAS whose reason
    /// write fails still stands resolved (the error reports the reason
    /// gap; the decision is already terminal and authoritative).
    public func resolveWithReason(
        id: ApprovalID,
        decision: ApprovalDecision,
        fingerprint: ActionFingerprint,
        identity: ApprovalIdentity,
        reason: String?,
        now: Date
    ) async throws(PendingApprovalError) -> PendingApproval {
        let canonical: String?
        switch decision {
        case .deny:
            guard let text = Self.canonicalRejectionReason(reason) else {
                throw PendingApprovalError.invalidRequest
            }
            canonical = text
        case .allowOnce, .createRule:
            guard reason == nil else {
                throw PendingApprovalError.invalidRequest
            }
            canonical = nil
        }
        let resolved = try await resolve(
            id: id,
            decision: decision,
            fingerprint: fingerprint,
            identity: identity,
            now: now
        )
        if let canonical {
            try recordRejectionReason(id: id, reason: canonical, now: now)
        }
        return resolved
    }

    /// The recorded rejection reason for a denied row, if one landed.
    /// Nil for approvals, for rows resolved without this call, and for
    /// unknown ids. Display only: never authority.
    public func rejectionReason(for id: ApprovalID) -> String? {
        let loaded: [RejectionReasonRecord]
        do {
            loaded = try reasons.withLock(timeout: Self.lockTimeout) {
                reasons.load().filter { $0.schemaVersion == 1 }
            }
        } catch {
            // swallow: display only, never authority
            return nil
        }
        return loaded.first(where: { $0.id == id.rawValue })?.reason
    }

    /// Single-line, trimmed, bounded reason text. Rejects empties,
    /// over-long text, and control characters (fail closed: the human
    /// retypes instead of landing a confusing record).
    public static func canonicalRejectionReason(_ reason: String?) -> String? {
        guard let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines),
            trimmed.isEmpty == false,
            trimmed.count <= 500
        else {
            return nil
        }
        for scalar in trimmed.unicodeScalars {
            let value = scalar.value
            if value < 0x20 || value == 0x7F || (value >= 0x80 && value <= 0x9F) {
                return nil
            }
        }
        return trimmed
    }

    public func expire(id: ApprovalID, now: Date) async throws(PendingApprovalError) -> PendingApproval {
        try mutate(now: now) { records throws(PendingApprovalError) in
            let (record, next) = try PendingApprovalLedger.expire(records: records, id: id, now: now)
            return Mutation(record: record, records: next, event: .expired(record))
        }
    }

    public func cancel(id: ApprovalID, now: Date) async throws(PendingApprovalError) -> PendingApproval {
        try mutate(now: now) { records throws(PendingApprovalError) in
            let (record, next) = try PendingApprovalLedger.cancel(records: records, id: id, now: now)
            return Mutation(record: record, records: next, event: .canceled(record))
        }
    }

    public func consume(
        id: ApprovalID,
        fingerprint: ActionFingerprint,
        identity: ApprovalIdentity,
        now: Date
    ) async throws(PendingApprovalError) -> ApprovalConsumption {
        let outcome: (ApprovalConsumption, [PendingApprovalEvent])
        do {
            outcome = try withFileLock {
                let loaded = try loadRecords()
                let (consumption, next) = try PendingApprovalLedger.consume(
                    records: loaded,
                    id: id,
                    fingerprint: fingerprint,
                    identity: identity,
                    now: now
                )
                let saved = try writeRecords(next)
                let stored = ApprovalConsumption(
                    approval: Self.row(consumption.approval, in: saved),
                    decision: consumption.decision
                )
                let events = timeoutEvents(before: loaded, after: saved)
                    + [.consumed(stored.approval)]
                return (stored, events)
            }
        } catch let error as PendingApprovalError {
            throw error
        } catch {
            throw PendingApprovalError.lockFailed
        }
        publish(outcome.1)
        return outcome.0
    }

    public func events() -> AsyncStream<PendingApprovalEvent> {
        AsyncStream { continuation in
            let id = UUID()
            subscribers[id] = continuation
            continuation.onTermination = { _ in
                Task { await self.removeSubscriber(id) }
            }
        }
    }

    private struct Mutation {
        var record: PendingApproval
        var records: [PendingApproval]
        var event: PendingApprovalEvent?
    }

    private func mutate(
        now: Date,
        _ body: ([PendingApproval]) throws(PendingApprovalError) -> Mutation
    ) throws(PendingApprovalError) -> PendingApproval {
        let outcome: (PendingApproval, [PendingApprovalEvent])
        do {
            outcome = try withFileLock {
                let loaded = try loadRecords()
                let mutation = try body(loaded)
                // Hand back the rows as saved (read back from their lines),
                // not as built: every later call, and every other process,
                // sees the saved values, so the call that wrote must too.
                let saved = try writeRecords(mutation.records)
                let record = Self.row(mutation.record, in: saved)
                let events = timeoutEvents(before: loaded, after: saved)
                    + [mutation.event.map { Self.event($0, carrying: record) }].compactMap { $0 }
                return (record, events)
            }
        } catch let error as PendingApprovalError {
            throw error
        } catch {
            throw PendingApprovalError.lockFailed
        }
        publish(outcome.1)
        return outcome.0
    }

    private func persistSweep(now: Date) throws(PendingApprovalError) -> [PendingApproval] {
        let outcome: ([PendingApproval], [PendingApprovalEvent])
        do {
            outcome = try withFileLock {
                let loaded = try loadRecords()
                let swept = PendingApprovalLedger.sweep(loaded, now: now)
                guard swept != loaded else { return (loaded, []) }
                let saved = try writeRecords(swept)
                return (saved, timeoutEvents(before: loaded, after: saved))
            }
        } catch let error as PendingApprovalError {
            throw error
        } catch {
            throw PendingApprovalError.lockFailed
        }
        publish(outcome.1)
        return outcome.0
    }

    /// `record` as saved: its row in `saved` (the same id), so a returned
    /// row carries the read-back dates every other reader sees.
    private static func row(_ record: PendingApproval, in saved: [PendingApproval]) -> PendingApproval {
        saved.first(where: { $0.id == record.id }) ?? record
    }

    private static func event(
        _ event: PendingApprovalEvent,
        carrying record: PendingApproval
    ) -> PendingApprovalEvent {
        switch event {
        case .created: .created(record)
        case .resolved: .resolved(record)
        case .expired: .expired(record)
        case .canceled: .canceled(record)
        case .timedOut: .timedOut(record)
        case .consumed: .consumed(record)
        }
    }

    private func timeoutEvents(
        before: [PendingApproval],
        after: [PendingApproval]
    ) -> [PendingApprovalEvent] {
        let previous = Dictionary(before.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return after.compactMap { record in
            guard case .timedOut = record.state else { return nil }
            if let existing = previous[record.id], case .timedOut = existing.state {
                return nil
            }
            return .timedOut(record)
        }
    }

    private func publish(_ events: [PendingApprovalEvent]) {
        for event in events {
            for continuation in subscribers.values {
                continuation.yield(event)
            }
        }
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
    }

    /// What this instance last read or wrote, keyed by the rows file's
    /// stamp. Every hook ask records a row under the exclusive file lock, so
    /// decoding and re-encoding the whole file each time made asks queue
    /// behind each other and grow slower with the file (14 ms per ask at 120
    /// rows on a 4-vCPU Linux host, ~100 ms at 8 agents at once). Any other
    /// writer (the CLI's approve, another process) changes the stamp, so its
    /// rows are read on the next call. Same scheme as `AllowOnceStore`.
    private struct LedgerCache {
        var stamp: FileStamp
        /// Exactly what `load` returns for the file: rows this instance wrote
        /// are cached as read back from their lines (dates keep whole
        /// seconds), so callers see the same values as any other reader.
        /// Review tokens hash these rows across processes.
        var records: [PendingApproval]
        /// `lines[i]` is `records[i]` as saved, when this instance wrote the
        /// file. Nil after a plain load: the file may then hold rows `load`
        /// skipped (corrupt, torn or another schema), which only a rewrite
        /// drops, and an append must not follow a torn last line.
        var lines: [String]?
    }

    private var ledgerCache: LedgerCache?

    /// The rows file's rows, from the cache while the stamp matches. A file
    /// that exists but cannot be read (EMFILE, EACCES, EIO, a directory)
    /// throws `encodeFailed`, never reads as an empty ledger, and leaves
    /// nothing cached: an empty view must not stick, and a write built on it
    /// would replace every row with the new ones. A missing file is empty.
    private func loadRecords() throws(PendingApprovalError) -> [PendingApproval] {
        let stamp = store.stamp()
        if let stamp, let cache = ledgerCache, cache.stamp == stamp {
            return cache.records
        }
        ledgerCache = nil
        let records: [PendingApproval]
        do {
            records = try store.loadChecked().filter { $0.schemaVersion == 1 }.map(\.approval)
        } catch {
            throw PendingApprovalError.encodeFailed
        }
        // Stamp taken before the read: a write racing the read changes the
        // stamp, so the next load reads again rather than trusting this one.
        ledgerCache = stamp.map { LedgerCache(stamp: $0, records: records, lines: nil) }
        return records
    }

    /// Saves `records` and returns them as saved: read back from their
    /// lines, exactly what `load` (any process) returns for the file.
    @discardableResult
    private func writeRecords(_ records: [PendingApproval]) throws(PendingApprovalError) -> [PendingApproval] {
        do {
            if let current = store.stamp(), let cache = ledgerCache, cache.stamp == current,
               var lines = cache.lines, lines.count == cache.records.count
            {
                // The file is exactly what this instance last wrote.
                if cache.records == records {
                    // A repeated ask reuses its waiting row: nothing to write.
                    return cache.records
                }
                if records.count == cache.records.count + 1,
                   records.dropLast().elementsEqual(cache.records),
                   let added = records.last
                {
                    // A fresh ask appends one row: append its line instead of
                    // rewriting them all.
                    let line = try Self.encodeLine(added)
                    let readBack = try Self.decodeLine(line)
                    ledgerCache = nil
                    try store.append(line: line)
                    lines.append(line)
                    let saved = cache.records + [readBack]
                    ledgerCache = store.stamp().map { LedgerCache(stamp: $0, records: saved, lines: lines) }
                    return saved
                }
            }
            let (lines, saved) = try encodedLines(for: records, reusing: ledgerCache)
            ledgerCache = nil
            try store.save(lines: lines)
            ledgerCache = store.stamp().map { LedgerCache(stamp: $0, records: saved, lines: lines) }
            return saved
        } catch {
            ledgerCache = nil
            // RVFileStore boundary: every save failure (encode or IO) becomes
            // the domain persistence error, so withFileLock only ever sees
            // lock-acquisition or lock-setup failures (FileLockedJSONLStoreError),
            // never untranslated save failures.
            throw PendingApprovalError.encodeFailed
        }
    }

    private static func encodeLine(
        _ approval: PendingApproval,
        encoder: JSONEncoder = FileLockedJSONLStore<PendingApprovalRecord>.lineEncoder()
    ) throws(FileLockedJSONLStoreError) -> String {
        try FileLockedJSONLStore<PendingApprovalRecord>.encodeLine(
            PendingApprovalRecord(schemaVersion: 1, approval: approval), encoder: encoder)
    }

    private static func decodeLine(
        _ line: String,
        decoder: JSONDecoder = FileLockedJSONLStore<PendingApprovalRecord>.lineDecoder()
    ) throws(FileLockedJSONLStoreError) -> PendingApproval {
        try FileLockedJSONLStore<PendingApprovalRecord>.decodeLine(line, decoder: decoder).approval
    }

    /// Saved lines for `records`, and the rows as `load` will read them back,
    /// re-encoding only rows the cache does not hold verbatim (matched by
    /// full equality). Ledger transitions keep row order (sweep flips states
    /// in place, create appends), so a forward merge against the cached rows
    /// finds each reusable line; a row it does not find nearby is encoded
    /// again and read back from its new line.
    private func encodedLines(
        for records: [PendingApproval],
        reusing cache: LedgerCache?
    ) throws(FileLockedJSONLStoreError) -> (lines: [String], saved: [PendingApproval]) {
        let cachedRecords = cache?.records ?? []
        let cachedLines = cache?.lines ?? []
        let reusable = cachedLines.count == cachedRecords.count ? cachedRecords.count : 0
        let encoder = FileLockedJSONLStore<PendingApprovalRecord>.lineEncoder()
        let decoder = FileLockedJSONLStore<PendingApprovalRecord>.lineDecoder()
        var lines: [String] = []
        var saved: [PendingApproval] = []
        lines.reserveCapacity(records.count)
        saved.reserveCapacity(records.count)
        var cursor = 0
        for record in records {
            var hit: Int?
            var probe = cursor
            while probe < min(reusable, cursor + 64) {
                if cachedRecords[probe] == record {
                    hit = probe
                    break
                }
                probe += 1
            }
            if let hit {
                lines.append(cachedLines[hit])
                saved.append(cachedRecords[hit])
                cursor = hit + 1
            } else {
                let line = try Self.encodeLine(record, encoder: encoder)
                lines.append(line)
                saved.append(try Self.decodeLine(line, decoder: decoder))
            }
        }
        return (lines, saved)
    }

    /// Maximum retained rejection reasons. Past the cap the oldest
    /// records evict; the terminal decisions they annotated stand.
    private static let maxRejectionReasons = 1024

    private static func rejectionReasonsFile(inConfigDir configDir: URL) -> URL {
        RVPolicyPaths.pendingRejectionReasonsFile(inConfigDir: configDir)
    }

    private static func rejectionReasonsLockFile(inConfigDir configDir: URL) -> URL {
        RVPolicyPaths.pendingRejectionReasonsLockFile(inConfigDir: configDir)
    }

    private func recordRejectionReason(
        id: ApprovalID,
        reason: String,
        now: Date
    ) throws(PendingApprovalError) {
        do {
            try reasons.withLock(timeout: Self.lockTimeout) {
                var loaded = reasons.load().filter { $0.schemaVersion == 1 }
                loaded.removeAll(where: { $0.id == id.rawValue })
                loaded.append(
                    RejectionReasonRecord(
                        schemaVersion: 1,
                        id: id.rawValue,
                        reason: reason,
                        decidedAt: now
                    )
                )
                if loaded.count > Self.maxRejectionReasons {
                    loaded.sort(by: { $0.decidedAt < $1.decidedAt })
                    loaded.removeFirst(loaded.count - Self.maxRejectionReasons)
                }
                try reasons.save(loaded)
            }
        } catch let error as PendingApprovalError {
            throw error
        } catch let error as FileLockedJSONLStoreError {
            switch error {
            case .lockFailed:
                throw PendingApprovalError.lockFailed
            case .encodeFailed, .ioFailed:
                throw PendingApprovalError.encodeFailed
            }
        } catch {
            throw PendingApprovalError.encodeFailed
        }
    }

    private func withFileLock<T>(_ body: () throws -> T) throws -> T {
        do {
            return try store.withLock(timeout: Self.lockTimeout, body)
        } catch let error as FileLockedJSONLStoreError {
            // Only FileLockedJSONLStoreError-originated failures are caught here:
            // the body throws domain errors (writeRecords translates save
            // failures). IO from lock setup collapses into encodeFailed —
            // fail-closed, and both map to ipcError for callers.
            switch error {
            case .lockFailed:
                throw PendingApprovalError.lockFailed
            case .encodeFailed, .ioFailed:
                throw PendingApprovalError.encodeFailed
            }
        }
    }
}

/// Human-supplied rejection reason, keyed by approval id. An annotation
/// on the terminal decision, never authority: enforcement reads the
/// resolved row, reviewers read this for the why.
private struct RejectionReasonRecord: Codable, Sendable {
    var schemaVersion: Int
    var id: String
    var reason: String
    var decidedAt: Date
}

private struct PendingApprovalRecord: Codable, Sendable {
    var schemaVersion: Int
    var approval: PendingApproval
}
