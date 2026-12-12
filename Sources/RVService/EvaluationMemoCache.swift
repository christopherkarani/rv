import Foundation
import RVDomain
import RVEngine
import Synchronization

/// Recent shell calls' pure derivations (`EvaluationMemo`), so an agent
/// repeating an identical command (`git status`, a test loop) re-derives no
/// parse or pack scan rv already made for it.
///
/// This caches derivations, never a verdict. Every shell decision reads
/// per-call state: the git probe reads `.git/HEAD`, the filesystem probe
/// resolves the cwd and operands, the alias-resolution pass follows
/// symlinks, and the commit check looks for rv's hook; the posture, Policy
/// gate, allow-once grants, script check and judge come after. None of that
/// is a function of (command, cwd, host, mode, config), so a cached verdict
/// could not be proven equal to a fresh one. What a memo holds is: views,
/// segments, alias expansions, unwraps, the pack scan, the commit check's
/// engine-only answer, and candidate spellings, each a pure function of the
/// command text and the packs; plus analysis and apply results, keyed by
/// their whole input including the probe worlds this call read. Probes,
/// resolution, exemptions, policy inputs and everything after the policy
/// phase run fresh on every call, and every audit and decision-log row is
/// written exactly as before.
///
/// An entry is used only with the packs it was derived from (snapshots and
/// compiled set, `PacksVersion`: a pack reload drops every entry), within `lifetime`, for
/// the same command bytes, cwd and enabled packs. Never stored: commands
/// over `maximumCommandBytes`, and commands naming `~user` (that spelling
/// reads the user database, outside the key).
struct EvaluationMemoCache: Sendable {
    struct Key: Hashable, Sendable {
        let command: String
        let cwd: String?
        let enabledPacks: [PackID]
    }

    /// The packs a memo was derived from: every snapshot, and which compiled.
    struct PacksVersion: Equatable, Sendable {
        let snapshots: [PackSnapshot]
        let compiled: [PackID]
    }

    static let capacity = 512
    static let lifetime: TimeInterval = 60
    static let maximumCommandBytes = 16 * 1024

    private struct Entry: Sendable {
        var memo: EvaluationMemo
        var packs: PacksVersion
        var storedAt: Date
        var lastUse: UInt64
    }

    private var entries: [Key: Entry] = [:]
    private var tick: UInt64 = 0

    var count: Int { entries.count }

    static let shared = Mutex(EvaluationMemoCache())

    /// Whether `command` may be kept at all.
    static func admits(_ command: String) -> Bool {
        guard command.utf8.count <= maximumCommandBytes else { return false }
        return namesTildeUser(command) == false
    }

    /// `~name`, `~+`, `~-`, or a quote after a tilde (`~"root"`, which
    /// normalization may unquote): a tilde not followed by `/` or a word end.
    static func namesTildeUser(_ command: String) -> Bool {
        var previousWasTilde = false
        for scalar in command.unicodeScalars {
            if previousWasTilde, " \t\n/;|&)".unicodeScalars.contains(scalar) == false { return true }
            previousWasTilde = scalar == "~"
        }
        return false
    }

    /// The memo kept for `key`, if derived from `packs` within `lifetime`.
    mutating func memo(for key: Key, packs: PacksVersion, at now: Date) -> EvaluationMemo? {
        guard var entry = entries[key] else { return nil }
        guard entry.packs == packs, now >= entry.storedAt, now.timeIntervalSince(entry.storedAt) < Self.lifetime else {
            entries[key] = nil
            return nil
        }
        tick &+= 1
        entry.lastUse = tick
        entries[key] = entry
        return entry.memo
    }

    mutating func keep(_ memo: EvaluationMemo, for key: Key, packs: PacksVersion, at now: Date) {
        guard memo.isEnabled, Self.admits(key.command) else { return }
        tick &+= 1
        entries[key] = Entry(memo: memo, packs: packs, storedAt: now, lastUse: tick)
        guard entries.count > Self.capacity else { return }
        entries = entries.filter { now >= $0.value.storedAt && now.timeIntervalSince($0.value.storedAt) < Self.lifetime }
        while entries.count > Self.capacity, let oldest = entries.min(by: { $0.value.lastUse < $1.value.lastUse }) {
            entries[oldest.key] = nil
        }
    }

    mutating func removeAll() {
        entries = [:]
    }

    /// Whether an entry is held for `key`, whatever its packs or age.
    func holds(_ key: Key) -> Bool {
        entries[key] != nil
    }

    /// The memo to start a shell-door call with: the one kept for this
    /// call's key, or a fresh one.
    static func checkOut(_ request: EvaluationRequest, cwd: WorkingDirectory?, packs: PacksVersion) -> EvaluationMemo {
        let key = Key(command: request.command.rawValue, cwd: cwd?.rawValue, enabledPacks: request.enabledPacks)
        return shared.withLock { $0.memo(for: key, packs: packs, at: Date()) } ?? EvaluationMemo()
    }

    /// Keeps the call's memo for the next identical call.
    static func checkIn(_ memo: EvaluationMemo, _ request: EvaluationRequest, cwd: WorkingDirectory?, packs: PacksVersion) {
        let key = Key(command: request.command.rawValue, cwd: cwd?.rawValue, enabledPacks: request.enabledPacks)
        shared.withLock { $0.keep(memo, for: key, packs: packs, at: Date()) }
    }
}
