import Foundation
import RVDomain
import RVFileStore
import RVPolicy

/// Identities needed to prove a protected workspace still belongs to RV.
///
/// These are not live file descriptors or mount objects. Recovery uses them
/// to decide whether a directory, lock, image, or mount is the one this
/// workspace created.
struct WorkspaceDurableIdentity: Equatable, Sendable, Codable {
    var savedPath: String
    var savedDevice: UInt64
    var savedInode: UInt64
    var quarantinePath: String
    var volumeDevice: UInt64
    var disk: String
    var mountSource: String
    var imagePath: String?
    var imageDevice: UInt64?
    var imageInode: UInt64?
    var lockPath: String
    var lockDevice: UInt64
    var lockInode: UInt64
    var ownerToken: UUID
    var snapshotPath: String
    var snapshotDevice: UInt64
    var snapshotInode: UInt64
    /// The private copy, where it is a folder (Linux): the project then
    /// stayed where it was, so `savedPath` is the project itself and there
    /// is no quarantine, disk or mount to name.
    var copy: WorkspaceCopyIdentity?
}

/// A private copy's folder, as it was made. A file system may give a removed
/// folder's inode number to the next one, so its time of birth counts too,
/// where the file system keeps one.
struct WorkspaceCopyIdentity: Equatable, Sendable, Codable {
    var path: String
    var device: UInt64
    var inode: UInt64
    var createdSeconds: Int64?
    var createdNanoseconds: UInt32?
}

/// One line in the workspace lifecycle log.
struct WorkspaceLifecycleRecord: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Equatable, Sendable {
        case created
        case runtimeStarted
        case runtimeEnded
        case recoveryBegan
        case childTeardownCompleted
        case publicationCompleted
        case mountCleanupCompleted
        case originalRestored
        case recoveryCompleted
        case recoveryBlocked
        case closed
        /// The persistent host bound its control endpoint. Not proof of liveness.
        case hostStarted
    }

    var kind: Kind
    var workspace: UUID
    var originalPath: String
    var protectedPath: String
    let volumeDevice: UInt64?
    let disk: String?
    let runtime: UUID?
    var recordedAt: Date
    var identity: WorkspaceDurableIdentity?
    var processGroup: Int64?
    var processStartSeconds: Int64?
    var processStartMicroseconds: Int64?
    var blockReason: String?
    /// Persistent host that bound the control endpoint. Absent on older lines.
    var host: UUID?
    /// Why a runtime ended, when rv ended it on purpose (`timeout`).
    /// Absent for an ordinary exit and on older lines.
    var endReason: String?
    /// The boot `processStartSeconds` counts from, where it counts from one
    /// (Linux).
    var processBoot: String?
}

/// Append-only workspace lifetime log. Not the denial ledger.
typealias WorkspaceLifecycleLog = RecordJournal<WorkspaceLifecycleRecord>
typealias WorkspaceLifecycleStore = RecordJournalStore<WorkspaceLifecycleRecord>
typealias WorkspaceLogLoad = WorkspaceLifecycleLog.Load

extension RecordJournalStore<WorkspaceLifecycleRecord> {
    static let production = file(WorkspaceLifecycleLog.productionURL())
}

/// Outcome of opportunistic lifecycle-log compaction. Refusals leave the
/// file untouched; compaction must never erase evidence it cannot read.
enum WorkspaceLifecycleCompactResult: Equatable, Sendable {
    /// At or below the threshold; untouched.
    case skippedSmall
    /// Above the threshold but no closed workspace to drop; untouched.
    case skippedNothingDead
    /// Lock, read, or rewrite failed; the file is untouched (on rewrite
    /// failure the rename never ran).
    case refusedUnreadable
    /// Trailing partial line; untouched.
    case refusedTorn
    /// Non-trailing undecodable line, or non-UTF-8 bytes; untouched.
    case refusedCorrupt
    /// Rewrote the file, dropping only closed workspaces' lines.
    case compacted(dropped: Int, kept: Int)
}

extension RecordJournal<WorkspaceLifecycleRecord> {
    /// `$HOME/.config/rv/workspace-sessions.jsonl`. Ignores `XDG_CONFIG_HOME`.
    static func productionURL() -> URL? {
        HomeDirectory.processConfigDirectory()?
            .appendingPathComponent("workspace-sessions.jsonl", isDirectory: false)
    }

    /// Compaction runs only when the log exceeds this size.
    static var compactThresholdBytes: Int { 1_048_576 }

    /// Drops lines of workspaces recovery classifies as closed when the log
    /// exceeds `thresholdBytes`.
    ///
    /// Recovery filters to open workspaces before every decision, so removing
    /// closed workspaces' lines changes no assessment. Kept lines are
    /// rewritten byte-identical; only dead lines disappear. Refuses (leaving
    /// the file untouched) when the log is torn, corrupt, or unreadable:
    /// compaction must never erase evidence it cannot understand. Runs under
    /// the same cross-process lock as appends, so concurrent appends wait
    /// and then land on the compacted file; lock-free readers see the old or
    /// the new file whole via atomic rename.
    static func compactIfNeeded(
        at url: URL,
        thresholdBytes: Int = compactThresholdBytes
    ) -> WorkspaceLifecycleCompactResult {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue
        guard let size, size > thresholdBytes else {
            return .skippedSmall
        }
        guard
            let outcome = JSONLAppendLog.withExclusiveLock(at: url, body: { locked in
                compactLocked(at: locked)
            })
        else {
            return .refusedUnreadable
        }
        return outcome
    }

    /// Per-workspace drop predicate input, computed by the shared stage
    /// machine (`WorkspaceSessionLifecycle.ShapeFacts`) so compaction and
    /// recovery read the journal one way. This predicate keeps the
    /// conservative delta recovery's phase walk allows: workspaces closing
    /// only through `.recoveryCompleted` stay (a later `.closed` line for
    /// the same id is still possible), and `.blocked`-but-well-formed
    /// streams stay because only recovery may decide their fate.
    private struct DropTally {
        var facts = WorkspaceSessionLifecycle.ShapeFacts()

        var droppable: Bool {
            facts.droppable
        }
    }

    private static func compactLocked(at url: URL) -> WorkspaceLifecycleCompactResult {
        guard let data = try? Data(contentsOf: url) else {
            return .refusedUnreadable
        }
        if data.isEmpty {
            return .skippedNothingDead
        }
        guard let text = String(data: data, encoding: .utf8) else {
            return .refusedCorrupt
        }
        let (lines, endsWithNewline) = Self.lines(text)
        let decoder = lineDecoder()
        var records: [WorkspaceLifecycleRecord?] = []
        records.reserveCapacity(lines.count)
        for (index, line) in lines.enumerated() {
            if line.isEmpty {
                records.append(nil)
                continue
            }
            guard let record = decodeLine(line, decoder: decoder) else {
                let isLast = index == lines.index(before: lines.endIndex)
                return isLast ? .refusedTorn : .refusedCorrupt
            }
            records.append(record)
        }
        var tallies: [UUID: DropTally] = [:]
        for record in records.compactMap({ $0 }) {
            tallies[record.workspace, default: DropTally()].facts.absorb(record)
        }
        let closedIDs = Set(tallies.compactMap { id, tally in tally.droppable ? id : nil })
        if closedIDs.isEmpty {
            return .skippedNothingDead
        }
        var kept: [String] = []
        kept.reserveCapacity(lines.count)
        var dropped = 0
        for (line, record) in zip(lines, records) {
            if let record, closedIDs.contains(record.workspace) {
                dropped += 1
                continue
            }
            kept.append(line)
        }
        if dropped == 0 {
            return .skippedNothingDead
        }
        var output = kept.joined(separator: "\n")
        if endsWithNewline, kept.isEmpty == false {
            output.append("\n")
        }
        OwnerOnlyFile.removeLeftovers(of: url)
        guard OwnerOnlyFile.replace(Data(output.utf8), at: url) != .notReplaced else {
            return .refusedUnreadable
        }
        return .compacted(dropped: dropped, kept: kept.count)
    }
}
