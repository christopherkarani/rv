import Foundation
import RVDomain
import RVFileStore

/// Step 8B.1: pending-code coordination + display projection ONLY. This file
/// is same-user writable and MUST NEVER be an authority source: there is no
/// `consume`, `hasGrant`, or `insertGranted` here by design. Spend/peek
/// authority lives in `EphemeralAllowOnceTable` (service-held memory).
/// `redeem` validates the typed code and flips the row as a projection +
/// fast-path single-use hint; the daemon's table is the authoritative
/// single-use enforcer.
public actor AllowOnceStore {
    /// Hard cap on projection-file rows, enforced on every write.
    static let maxStoredRows = 2048
    /// Hard cap on cached live unlock codes, enforced on every prune.
    static let maxLiveUnlockCodes = 1024

    nonisolated public let baseDirectory: URL
    private let store: FileLockedJSONLStore<AllowOnceRecord>
    private var liveUnlockCodes: [UnlockCacheKey: AllowOnceUnlockCode] = [:]
    /// Deny codes this instance issued, by code hash. Memory only: rvd's
    /// instance is the one that issues them, and it reads them back to name
    /// the whole command in the owner's redeem prompt. See `IssuedAllowOnce`.
    private var issuedCodes: [String: IssuedAllowOnce] = [:]

    public init(baseDirectory: URL) {
        self.baseDirectory = baseDirectory
        self.store = FileLockedJSONLStore(
            fileURL: RVPolicyPaths.allowOnceFile(inConfigDir: baseDirectory),
            lockURL: RVPolicyPaths.allowOnceLockFile(inConfigDir: baseDirectory),
            directoryURL: baseDirectory
        )
    }

    nonisolated public static func makeLive(home: HomeDirectory) -> AllowOnceStore {
        AllowOnceStore(baseDirectory: RVPolicyPaths.configDirectory(home: home))
    }

    /// Production config dir: `$HOME/.config/rv` only. Does not read `XDG_CONFIG_HOME`.
    nonisolated public static func processHomeConfigDirectory() -> URL? {
        guard let home = HomeDirectory.process() else {
            return nil
        }
        return URL(fileURLWithPath: home.rawValue, isDirectory: true)
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("rv", isDirectory: true)
    }

    public func mint(
        matchingView: MatchingView,
        cwd: WorkingDirectory,
        ruleID: RuleID?,
        tty: TTYCapability,
        now: Date,
        robot: Bool = false,
        ttl: TimeInterval = 24 * 60 * 60,
        maskedSegments: [String]? = nil,
        invocationPrefix: [String] = [],
        invocationDisplay: String? = nil
    ) async throws -> AllowOnceUnlockCode {
        guard allowsInteractiveAllowOnce(tty) else { throw AllowOnceError.ttyRequired }
        guard robot == false else { throw AllowOnceError.robotRefused }
        return try mintLocked(
            matchingView: matchingView, cwd: cwd, ruleID: ruleID, now: now, ttl: ttl,
            maskedSegments: maskedSegments, invocationPrefix: invocationPrefix,
            invocationDisplay: invocationDisplay, issuedCommand: nil)
    }

    /// rvd's pre-arm (`rv allow-once mint`), run only after the owner
    /// approved it in rvd. Like a deny code, the new code is remembered in
    /// memory with `rawCommand`, the exact text the owner typed, so a later
    /// redeem raises rvd's prompt naming it; the pending row keeps only the
    /// redacted head. A live pending row for the same command returns the
    /// code rvd already holds for it, or throws `alreadyPending`. The code
    /// is lost with this instance (an rvd restart).
    package func mintPreArmed(
        matchingView: MatchingView,
        cwd: WorkingDirectory,
        now: Date,
        ttl: TimeInterval = 24 * 60 * 60,
        maskedSegments: [String]? = nil,
        invocationPrefix: [String] = [],
        invocationDisplay: String? = nil,
        rawCommand: String
    ) throws -> AllowOnceUnlockCode {
        try mintLocked(
            matchingView: matchingView, cwd: cwd, ruleID: nil, now: now, ttl: ttl,
            maskedSegments: maskedSegments, invocationPrefix: invocationPrefix,
            invocationDisplay: invocationDisplay, issuedCommand: rawCommand)
    }

    /// Shared by `mint` and `mintPreArmed`. A non-nil `issuedCommand`
    /// records the new code as issued by this instance.
    private func mintLocked(
        matchingView: MatchingView,
        cwd: WorkingDirectory,
        ruleID: RuleID?,
        now: Date,
        ttl: TimeInterval,
        maskedSegments: [String]?,
        invocationPrefix: [String],
        invocationDisplay: String?,
        issuedCommand: String?
    ) throws -> AllowOnceUnlockCode {
        let trimmed = matchingView.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { throw AllowOnceError.emptyCommand }
        let view = MatchingView(trimmed)
        let fingerprint = grantFingerprint(view, invocationPrefix: invocationPrefix)
        let payloadDigest = maskedSegments.map(maskedPayloadContentDigest)
        let cacheKey = UnlockCacheKey(
            fingerprint: fingerprint.rawValue, cwd: cwd.rawValue, payloadDigest: payloadDigest?.rawValue
        )
        var lastError: AllowOnceError = .collision
        for _ in 0..<8 {
            let code = try generateAllowOnceCode()
            let hash = sha256Hex(code.rawValue)
            do {
                return try withFileLock {
                    switch try AllowOnceLedger.mint(
                        records: loadRecords(),
                        codeHash: hash,
                        fingerprint: fingerprint.rawValue,
                        redacted: redactCommand(view),
                        cwd: cwd,
                        ruleID: ruleID,
                        now: now,
                        ttl: ttl,
                        payloadDigest: payloadDigest?.rawValue,
                        invocationDisplay: invocationDisplay
                    ) {
                    case let .reused(records):
                        let written = try writeRecords(records)
                        pruneLiveUnlockCodes(against: written, now: now)
                        if let cached = liveUnlockCodes[cacheKey] {
                            return cached
                        }
                        throw AllowOnceError.alreadyPending
                    case let .appended(records):
                        let written = try writeRecords(records)
                        liveUnlockCodes[cacheKey] = code
                        if let issuedCommand {
                            issuedCodes[hash] = IssuedAllowOnce(
                                fingerprint: fingerprint,
                                cwd: cwd,
                                payloadDigest: payloadDigest,
                                command: issuedCommand,
                                ruleID: ruleID,
                                code: code,
                                expiresAt: Self.issuedExpiry(of: hash, in: written, now: now, ttl: ttl),
                                redeemed: false, origin: .preArmed, stop: nil
                            )
                        }
                        pruneLiveUnlockCodes(against: written, now: now)
                        return code
                    }
                }
            } catch let error as AllowOnceError where error == .collision {
                lastError = error
                continue
            }
        }
        throw lastError
    }

    /// Hook deny mint. Not TTY-gated. Returns a six-hex code, `earlierPending`, or nil.
    /// Writes `kind: .pending` only. Never plants a granted row. A live pending
    /// for the same command+cwd+payload is reused instead of minting a new code.
    /// TTL matches the pending-row TTL: the wire-delivered code is visible
    /// to the gated agent, so its bearer window stays short. `rawCommand`
    /// is the exact denied text; it is kept in memory only (see
    /// `IssuedAllowOnce.command`) and never written.
    package func mintFromDeny(
        matchingView: MatchingView,
        cwd: WorkingDirectory,
        ruleID: RuleID?,
        now: Date,
        ttl: TimeInterval = 15 * 60,
        maskedSegments: [String]? = nil,
        invocationPrefix: [String] = [],
        invocationDisplay: String? = nil,
        rawCommand: String? = nil,
        stop: AllowOnceStopContext? = nil
    ) async -> AllowOnceUnlockMint? {
        let trimmed = matchingView.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return nil }
        let view = MatchingView(trimmed)
        let fingerprint = grantFingerprint(view, invocationPrefix: invocationPrefix)
        let payloadDigest = maskedSegments.map(maskedPayloadContentDigest)
        let cacheKey = UnlockCacheKey(
            fingerprint: fingerprint.rawValue, cwd: cwd.rawValue, payloadDigest: payloadDigest?.rawValue
        )
        for _ in 0..<8 {
            let code: AllowOnceUnlockCode
            do {
                code = try generateAllowOnceCode()
            } catch {
                // swallow: no code is issued, so nothing can be unlocked
                return nil
            }
            let hash = sha256Hex(code.rawValue)
            do {
                return try withFileLock(nonBlocking: true) {
                    switch try AllowOnceLedger.mint(
                        records: loadRecords(),
                        codeHash: hash,
                        fingerprint: fingerprint.rawValue,
                        redacted: redactCommand(view),
                        cwd: cwd,
                        ruleID: ruleID,
                        now: now,
                        ttl: ttl,
                        payloadDigest: payloadDigest?.rawValue,
                        invocationDisplay: invocationDisplay
                    ) {
                    case let .reused(records):
                        let written = try writeRecords(records)
                        pruneLiveUnlockCodes(against: written, now: now)
                        if let cached = liveUnlockCodes[cacheKey] {
                            return .code(cached)
                        }
                        return .earlierPending
                    case let .appended(records):
                        let written = try writeRecords(records)
                        liveUnlockCodes[cacheKey] = code
                        issuedCodes[hash] = IssuedAllowOnce(
                            fingerprint: fingerprint,
                            cwd: cwd,
                            payloadDigest: payloadDigest,
                            command: rawCommand,
                            ruleID: ruleID,
                            code: code,
                            expiresAt: Self.issuedExpiry(of: hash, in: written, now: now, ttl: ttl),
                            redeemed: false, origin: .stop, stop: stop
                        )
                        pruneLiveUnlockCodes(against: written, now: now)
                        return .code(code)
                    }
                }
            } catch let error as AllowOnceError where error == .collision {
                continue
            } catch {
                // swallow: no code is issued, so nothing can be unlocked
                return nil
            }
        }
        return nil
    }

    /// Validates the typed code and flips the pending row as a projection +
    /// fast-path single-use hint. Step 8B.1: the flip creates NO authority;
    /// the CLI must attest to the daemon afterwards. `expectedFingerprint`
    /// binds the flip to the pre-LA display (TOCTOU); mismatch aborts.
    public func redeem(
        code: String,
        tty: TTYCapability,
        now: Date,
        robot: Bool = false,
        expectedFingerprint: String? = nil,
        expectedPayloadDigest: String? = nil
    ) async throws -> AllowOnceListRow {
        guard allowsInteractiveAllowOnce(tty) else { throw AllowOnceError.ttyRequired }
        guard robot == false else { throw AllowOnceError.robotRefused }
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized.count == 6, normalized.allSatisfy(\.isHexDigit) else {
            throw AllowOnceError.unknownCode
        }
        let hash = sha256Hex(normalized)
        return try withFileLock {
            switch try AllowOnceLedger.redeem(
                records: loadRecords(),
                codeHash: hash,
                now: now,
                expectedFingerprint: expectedFingerprint,
                expectedPayloadDigest: expectedPayloadDigest
            ) {
            case let .expired(records):
                let written = try writeRecords(records)
                pruneLiveUnlockCodes(against: written, now: now)
                throw AllowOnceError.expired
            case let .granted(records, row):
                let written = try writeRecords(records)
                pruneLiveUnlockCodes(against: written, now: now)
                return row
            }
        }
    }

    /// Single locked read of a live pending row: display row + action
    /// fingerprint, atomically. The redeem ceremony captures both BEFORE
    /// LocalAuthentication and re-checks fingerprint + full row under
    /// the redeem lock, so a swapped file between display and attest
    /// aborts instead of attesting a row the human never reviewed.
    public func validatePending(
        code: String,
        now: Date
    ) async -> (row: AllowOnceListRow, fingerprint: String, payloadDigest: String?)? {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard AllowOnceUnlockCode(validating: normalized) != nil else { return nil }
        let hash = sha256Hex(normalized)
        // swallow: a lock or read failure validates no code, so nothing is granted
        return (try? withFileLock {
            AllowOnceLedger.pendingRow(in: loadRecords(), codeHash: hash, now: now)
        }).flatMap { record in
            AllowOnceLedger.rows(records: [record], now: now).first.map {
                (
                    row: $0,
                    fingerprint: record.commandFingerprint.rawValue,
                    payloadDigest: record.payloadDigest?.rawValue
                )
            }
        }
    }

    /// The deny code this instance issued for `codeHash`, while it is live.
    package func issued(codeHash: String, now: Date) -> IssuedAllowOnce? {
        guard let entry = issuedCodes[codeHash], entry.expiresAt > now else { return nil }
        return entry
    }

    /// Every hook-stop code this instance issued that is still live and
    /// not yet redeemed, by code hash: the asks the menu bar may show (K2).
    /// Pre-armed codes are the owner's own and are left out; so is a code
    /// issued without the exact command, which no prompt may approve.
    package func liveStops(now: Date) -> [String: IssuedAllowOnce] {
        issuedCodes.filter { _, issued in
            issued.origin == .stop && issued.redeemed == false && issued.expiresAt > now && issued.command != nil
        }
    }

    /// Display flip after rvd itself planted a grant for an issued code
    /// (the menu bar's approval, K2): the pending row turns granted, as the
    /// CLI flips it after a terminal redeem, so `rv wait` sees the answer.
    /// Projection only: rvd's memory table holds the grant whatever this
    /// file says. The lock is taken without blocking rvd's actor for long:
    /// while another process holds it, this waits `pause` and tries again,
    /// up to `attempts` times. A row that no longer matches what rvd issued
    /// is left alone. True when the row is granted.
    @discardableResult
    package func projectRedeemed(
        codeHash: String, now: Date, attempts: Int = 40, pause: Duration = .milliseconds(25)
    ) async -> Bool {
        for attempt in 1...max(1, attempts) {
            guard let issued = issuedCodes[codeHash] else { return false }
            do {
                return try withFileLock(nonBlocking: true) {
                    guard case let .granted(records, _) = try AllowOnceLedger.redeem(
                        records: loadRecords(), codeHash: codeHash, now: now,
                        expectedFingerprint: issued.fingerprint.rawValue,
                        expectedPayloadDigest: issued.payloadDigest?.rawValue)
                    else { return false }
                    let written = try writeRecords(records)
                    pruneLiveUnlockCodes(against: written, now: now)
                    return true
                }
            } catch AllowOnceError.lockFailed where attempt < attempts {
                // swallow: a cancelled pause only retries sooner; the attempt count still bounds it
                try? await Task.sleep(for: pause)
            } catch {
                return false
            }
        }
        return false
    }

    /// rvd planted the grant for this issued code. The code is spent, so a
    /// later deny for the same command must not hand it out again.
    package func markIssuedRedeemed(codeHash: String) {
        guard let issued = issuedCodes[codeHash] else { return }
        issuedCodes[codeHash]?.redeemed = true
        let key = UnlockCacheKey(
            fingerprint: issued.fingerprint.rawValue, cwd: issued.cwd.rawValue,
            payloadDigest: issued.payloadDigest?.rawValue)
        if liveUnlockCodes[key] == issued.code {
            liveUnlockCodes.removeValue(forKey: key)
        }
    }

    /// Daemon projection write: records a memory-table plant/consume as a
    /// display row so `rv allow-once list` stays truthful. Best-effort,
    /// display-only: nothing reads these rows for authority. Non-blocking:
    /// a display-only write must never stall the daemon ceremony path on a
    /// held lock; a missed projection just leaves `list` one row stale.
    package func project(
        lifecycle: AllowOnceLifecycle,
        matchingView: MatchingView,
        cwd: WorkingDirectory,
        codeHash: String,
        now: Date,
        ttl: TimeInterval = 24 * 60 * 60,
        maskedSegments: [String]? = nil,
        invocationPrefix: [String] = [],
        invocationDisplay: String? = nil
    ) async {
        let record = AllowOnceRecord(
            schemaVersion: 1,
            lifecycle: lifecycle,
            codeHash: CodeHash(rawValue: codeHash),
            commandFingerprint: grantFingerprint(matchingView, invocationPrefix: invocationPrefix),
            commandRedacted: redactCommand(matchingView),
            cwd: cwd,
            ruleID: nil,
            createdAt: now,
            expiresAt: now.addingTimeInterval(ttl),
            payloadDigest: maskedSegments.map(maskedPayloadContentDigest),
            invocationDisplay: invocationDisplay
        )
        // swallow: an unstored record has no code that validates, so it grants nothing
        try? withFileLock(nonBlocking: true) {
            var records = loadRecords()
            records.append(record)
            let written = try writeRecords(records)
            pruneLiveUnlockCodes(against: written, now: now)
        }
    }

    /// Live codes rvd issued on a deny (not ones armed ahead with
    /// `rv unlock mint`), read without the lock and without writing. For
    /// a viewer (`rv term`); never authority (see the type's note).
    nonisolated public func stopsWaitingSnapshot(now: Date) -> [AllowOnceListRow] {
        AllowOnceLedger.rows(records: store.load().filter { $0.schemaVersion == 1 }, now: now)
            .filter { $0.kind == .pending && $0.ruleID != nil }
    }

    public func list(now: Date) async -> [AllowOnceListRow] {
        AllowOnceLedger.rows(records: loadRecords(), now: now)
    }

    public func clear(tty: TTYCapability, now: Date) async throws {
        guard allowsInteractiveAllowOnce(tty) else { throw AllowOnceError.ttyRequired }
        try withFileLock {
            liveUnlockCodes.removeAll()
            _ = try writeRecords(AllowOnceLedger.keepConsumed(records: loadRecords(), now: now))
        }
    }

    private var fileURL: URL {
        RVPolicyPaths.allowOnceFile(inConfigDir: baseDirectory)
    }

    private struct UnlockCacheKey: Hashable, Sendable {
        var fingerprint: String
        var cwd: String
        // M1: same-view different-payload mints must not share a code.
        var payloadDigest: String?
    }

    /// The rows as this instance last read or wrote them, valid while the
    /// file's stamp is unchanged. Every deny mints through this file, and
    /// it holds up to `maxStoredRows` rows: decoding and re-encoding all of
    /// them per deny made deny latency grow with the ledger (15 ms at 40
    /// rows, ~300 ms at 1 900). Any other writer (the CLI's redeem, another
    /// instance) saves by rename, which changes the stamp and forces a
    /// fresh read. Writes reuse the cached lines, and a mint that only adds
    /// a row appends one line. The file is a projection, never an
    /// authority, so a cache can at worst show a stale row, never grant one.
    private struct LedgerCache {
        var stamp: FileStamp
        /// Exactly what `load` returns for the file: rows this instance wrote
        /// are cached as read back from their lines (dates keep whole
        /// seconds), so rvd decides expiry on the same values as the CLI's
        /// redeem and list in another process.
        var records: [AllowOnceRecord]
        /// `lines[i]` is `records[i]` as saved, when known.
        var lines: [String]?
    }

    private var ledgerCache: LedgerCache?

    private func loadRecords() -> [AllowOnceRecord] {
        let stamp = store.stamp()
        if let stamp, let cache = ledgerCache, cache.stamp == stamp {
            return cache.records
        }
        let records = store.load().filter { $0.schemaVersion == 1 }
        // Stamp taken before the read: a write racing the read changes the
        // stamp, so the next load reads again rather than trusting this one.
        ledgerCache = stamp.map { LedgerCache(stamp: $0, records: records, lines: nil) }
        return records
    }

    /// Saves through the row cap; returns the rows as saved, read back from
    /// their lines exactly as any other reader of the file sees them (dates
    /// keep whole seconds), so callers prune the live-code cache against
    /// on-disk truth. A row set identical to the cached file content is not
    /// rewritten.
    private func writeRecords(_ records: [AllowOnceRecord]) throws -> [AllowOnceRecord] {
        let capped = AllowOnceLedger.capped(records: records, maxRows: Self.maxStoredRows)
        let current = store.stamp()
        do {
            if let current, let cache = ledgerCache, cache.stamp == current {
                if cache.records == capped {
                    return cache.records
                }
                // A fresh deny appends one row to the file this instance
                // last wrote: append that line instead of rewriting them all.
                if var lines = cache.lines, lines.count == cache.records.count,
                   capped.count == cache.records.count + 1,
                   capped.dropLast().elementsEqual(cache.records),
                   let added = capped.last
                {
                    let line = try FileLockedJSONLStore<AllowOnceRecord>.encodeLine(added)
                    let readBack = try FileLockedJSONLStore<AllowOnceRecord>.decodeLine(line)
                    let saved = cache.records + [readBack]
                    ledgerCache = nil
                    try store.append(line: line)
                    lines.append(line)
                    ledgerCache = store.stamp().map { LedgerCache(stamp: $0, records: saved, lines: lines) }
                    return saved
                }
            }
            let (lines, saved) = try encodedLines(for: capped, reusing: ledgerCache)
            ledgerCache = nil
            try store.save(lines: lines)
            ledgerCache = store.stamp().map { LedgerCache(stamp: $0, records: saved, lines: lines) }
            return saved
        } catch {
            // Everything above throws FileLockedJSONLStoreError (typed), so
            // this catches exactly that.
            // RVFileStore boundary: every save failure (encode or IO) becomes
            // the domain persistence error, so withFileLock only ever sees
            // lock-acquisition or lock-setup failures (FileLockedJSONLStoreError),
            // never untranslated save failures.
            ledgerCache = nil
            throw AllowOnceError.encodeFailed
        }
    }

    /// When the pending row for `codeHash` expires as saved. Only a pending
    /// row counts: a granted or consumed row can share the six-hex code's
    /// hash (a collision with a spent code, a planted row) and, created
    /// later, sort after the fresh row once the cap re-sorts by creation.
    static func savedExpiry(of codeHash: String, in saved: [AllowOnceRecord]) -> Date? {
        saved.last { record in
            guard case .pending = record.lifecycle else { return false }
            return record.codeHash.rawValue == codeHash
        }?.expiresAt
    }

    /// Expiry of rvd's memory of a code it just issued. It must not outlive
    /// the row the CLI's redeem checks (the saved pending row), and it is
    /// never later than the mint's own deadline, whatever the saved row
    /// says: `issued` decides whether rvd raises the owner prompt and plants
    /// a grant, so no row on disk may lengthen it.
    static func issuedExpiry(
        of codeHash: String,
        in saved: [AllowOnceRecord],
        now: Date,
        ttl: TimeInterval
    ) -> Date {
        let deadline = now.addingTimeInterval(ttl)
        return min(savedExpiry(of: codeHash, in: saved) ?? deadline, deadline)
    }

    /// Saved lines for `records`, and the rows as `load` will read them
    /// back, re-encoding only rows the cache does not already hold verbatim
    /// (matched by full record equality). Ledger transitions keep row order
    /// (they drop, flip or append rows), so a forward merge against the
    /// cached rows finds each reusable line; a row it does not find nearby
    /// is encoded again and read back from its new line.
    private func encodedLines(
        for records: [AllowOnceRecord],
        reusing cache: LedgerCache?
    ) throws(FileLockedJSONLStoreError) -> (lines: [String], saved: [AllowOnceRecord]) {
        let cachedRecords = cache?.records ?? []
        let cachedLines = cache?.lines ?? []
        let reusable = cachedLines.count == cachedRecords.count ? cachedRecords.count : 0
        let encoder = FileLockedJSONLStore<AllowOnceRecord>.lineEncoder()
        let decoder = FileLockedJSONLStore<AllowOnceRecord>.lineDecoder()
        var lines: [String] = []
        var saved: [AllowOnceRecord] = []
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
                let line = try FileLockedJSONLStore<AllowOnceRecord>.encodeLine(record, encoder: encoder)
                lines.append(line)
                saved.append(try FileLockedJSONLStore<AllowOnceRecord>.decodeLine(line, decoder: decoder))
            }
        }
        return (lines, saved)
    }

    /// Drops cached codes with no live pending row in the just-written
    /// records (redeemed, expired, or cap-shed), then enforces the cache
    /// cap with deterministic sorted-key eviction. A same-user loop of
    /// distinct denies otherwise grows this map forever on the daemon.
    /// An evicted-but-live row still redeems from disk; only the mint
    /// fast-path answer degrades (to `alreadyPending`/`earlierPending`).
    private func pruneLiveUnlockCodes(against written: [AllowOnceRecord], now: Date) {
        var liveKeys = Set<UnlockCacheKey>()
        for record in written {
            guard case .pending = record.lifecycle, record.expiresAt > now else { continue }
            liveKeys.insert(UnlockCacheKey(
                fingerprint: record.commandFingerprint.rawValue,
                cwd: record.cwd.rawValue,
                payloadDigest: record.payloadDigest?.rawValue
            ))
        }
        liveUnlockCodes = liveUnlockCodes.filter { liveKeys.contains($0.key) }
        pruneIssuedCodes(against: written, now: now)
        guard liveUnlockCodes.count > Self.maxLiveUnlockCodes else { return }
        let victims = liveUnlockCodes.keys
            .sorted {
                ($0.fingerprint, $0.cwd, $0.payloadDigest ?? "")
                    < ($1.fingerprint, $1.cwd, $1.payloadDigest ?? "")
            }
            .dropFirst(Self.maxLiveUnlockCodes)
        for key in victims {
            liveUnlockCodes.removeValue(forKey: key)
        }
    }

    /// Keeps issued codes whose pending row is still live, plus redeemed
    /// ones until they expire (a retried redeem then answers "already
    /// planted" without a second prompt). Capped like the live-code cache,
    /// soonest expiry first out.
    private func pruneIssuedCodes(against written: [AllowOnceRecord], now: Date) {
        let livePending = Set(written.compactMap { record -> String? in
            guard case .pending = record.lifecycle, record.expiresAt > now else { return nil }
            return record.codeHash.rawValue
        })
        issuedCodes = issuedCodes.filter { hash, entry in
            entry.expiresAt > now && (entry.redeemed || livePending.contains(hash))
        }
        guard issuedCodes.count > Self.maxLiveUnlockCodes else { return }
        let victims = issuedCodes
            .sorted { ($0.value.expiresAt, $0.key) < ($1.value.expiresAt, $1.key) }
            .prefix(issuedCodes.count - Self.maxLiveUnlockCodes)
        for (hash, _) in victims {
            issuedCodes.removeValue(forKey: hash)
        }
    }

    /// Live-code cache size. Test seam only.
    package func liveUnlockCodeCountForTesting() -> Int {
        liveUnlockCodes.count
    }

    /// M5: LA-prompt budget — at most `maxLAPromptsPerWindow` device-owner
    /// prompts per sliding `laPromptWindow`. An agent with pty access can
    /// loop the genuine `rv allow-once` binary and fatigue the human into
    /// approving an attacker-chosen pending command (MFA fatigue); the
    /// budget caps that loop. The CLI reserves before every LA prompt in
    /// mint and redeem; false means "do not prompt, fail closed".
    ///
    /// Same-user writable like the projection file, so this is an
    /// anti-fatigue speed bump, not a security boundary against the file
    /// owner (who could delete the budget file). A corrupt or missing
    /// file self-heals to a fresh window rather than bricking approvals;
    /// a failed write fails closed.
    public static let maxLAPromptsPerWindow = 10
    public static let laPromptWindow: TimeInterval = 300

    /// m2: records the daemon epoch of a successful attestation. Returns
    /// true when a different epoch was previously recorded — the daemon
    /// restarted since the last attest, so every earlier memory approval
    /// died with the old table. First sighting (or an unreadable file)
    /// records and returns false. Display-only; never authority.
    public func noteAttestedEpoch(_ epoch: String) -> Bool {
        let url = RVPolicyPaths.attestedEpochFile(inConfigDir: baseDirectory)
        do {
            return try withFileLock {
                var previous: String?
                // swallow: display only (never authority); an unreadable file is a first sighting
                if let data = try? Data(contentsOf: url) {
                    // swallow: as above
                    previous = try? JSONDecoder().decode(String.self, from: data)
                }
                // swallow: display only; a failed write is retried at the next sighting
                try? FileManager.default.createDirectory(
                    at: baseDirectory, withIntermediateDirectories: true
                )
                // swallow: as above
                try? JSONEncoder().encode(epoch).write(to: url, options: .atomic)
                guard let previous, previous.isEmpty == false else { return false }
                return previous != epoch
            }
        } catch {
            return false
        }
    }

    public func reserveLAPrompt(now: Date) -> Bool {
        let url = RVPolicyPaths.laPromptBudgetFile(inConfigDir: baseDirectory)
        let cutoff = now.addingTimeInterval(-Self.laPromptWindow).timeIntervalSince1970
        do {
            return try withFileLock {
                var stamps: [TimeInterval] = []
                // swallow: an unreadable budget starts empty; it bounds prompts, it grants nothing
                if let data = try? Data(contentsOf: url),
                    // swallow: as above
                    let decoded = try? JSONDecoder().decode([TimeInterval].self, from: data)
                {
                    stamps = decoded
                }
                stamps = stamps.filter { $0 >= cutoff }
                guard stamps.count < Self.maxLAPromptsPerWindow else { return false }
                stamps.append(now.timeIntervalSince1970)
                // swallow: a missing directory fails the write below, which refuses the prompt
                try? FileManager.default.createDirectory(
                    at: baseDirectory, withIntermediateDirectories: true
                )
                do {
                    try JSONEncoder().encode(stamps).write(to: url, options: .atomic)
                } catch {
                    return false
                }
                return true
            }
        } catch {
            return false
        }
    }

    private func withFileLock<T>(nonBlocking: Bool = false, _ body: () throws -> T) throws -> T {
        do {
            return try store.withLock(nonBlocking: nonBlocking, body)
        } catch let error as FileLockedJSONLStoreError {
            // Only FileLockedJSONLStoreError-originated failures are caught here:
            // the body throws domain errors (writeRecords translates save
            // failures). IO from lock setup collapses into encodeFailed —
            // fail-closed, and both map to "store unavailable" for callers.
            switch error {
            case .lockFailed:
                throw AllowOnceError.lockFailed
            case .encodeFailed, .ioFailed:
                throw AllowOnceError.encodeFailed
            }
        }
    }
}

public func generateAllowOnceCode() throws -> AllowOnceUnlockCode {
    // Linux standalone has no SystemRandomNumberGenerator.fill; CSPRNG via the generator.
    var generator = SystemRandomNumberGenerator()
    let bytes = (0..<3).map { _ in UInt8.random(in: 0...255, using: &generator) }
    let raw = bytes.map { String(format: "%02x", $0) }.joined()
    guard let code = AllowOnceUnlockCode(validating: raw) else {
        throw AllowOnceError.encodeFailed
    }
    return code
}
