import Foundation
import RVDomain

/// Why automatic recovery stopped without destroying either copy of the work.
public struct WorkspaceRecoveryBlock: Equatable, Sendable {
    public var workspace: UUID?
    public var reason: Reason

    public enum Reason: String, Equatable, Sendable {
        case publicationConflict
        case missingVolume
        case ambiguousOwnership
        case ambiguousSavedTree
        case unprovenProcess
        case unrelatedMount
        case tornLog
        case corrupt
    }

    public init(workspace: UUID?, reason: Reason) {
        self.workspace = workspace
        self.reason = reason
    }
}

/// Where a test stops recovery after the corresponding event is durable.
/// On Linux `afterPublish` is when a landing cut short is out of the project
/// again, and there is nothing to unmount.
public struct WorkspaceRecoveryFault: Equatable, Sendable {
    public enum Boundary: Equatable, Sendable {
        case afterChildTeardown
        case afterPublish
        case afterUnmount
        case afterOriginalRestoration
        case beforeTerminalAppend
    }

    public var boundary: Boundary
}

public enum WorkspaceRecoveryAssessment: Equatable, Sendable {
    case clean
    case liveOwner(UUID?)
    case recoveryInProgress(UUID)
    case orphaned(UUID)
    case blocked(WorkspaceRecoveryBlock)
}

public enum WorkspaceRecoveryOutcome: Equatable, Sendable {
    case clean
    case recovered(UUID)
    case liveOwner(UUID?)
    case recoveryInProgress(UUID)
    case blocked(WorkspaceRecoveryBlock)
    case interrupted(WorkspaceRecoveryFault.Boundary)
    /// Filesystem or log IO failed. Another attempt may proceed. Nothing was marked finished.
    case failed
}

/// What abandoning a blocked workspace destroyed and kept.
///
/// `discarded` holds volume-side content that is gone: names that only
/// existed on the volume, plus names whose volume content differed from the
/// saved tree. `retained` holds names that only existed in the saved tree;
/// they survive in the restored original. Both lists are sorted relative
/// paths, capped, and advisory: they describe a volume that no longer exists.
public struct WorkspaceAbandonReport: Equatable, Sendable {
    public var workspace: UUID
    public var originalPath: String
    public var volumePresent: Bool
    public var discarded: [String]
    public var discardedCount: Int
    public var retained: [String]
    public var retainedCount: Int
    public var uncomparedCount: Int
    public var truncated: Bool
    /// The detached disk image that still holds the unpublished volume,
    /// moved to a name nothing sweeps. Nil when no image was left to keep
    /// (for example the publish had already completed).
    public var retainedImage: String?
    /// Build folders the box made, which no copy holds: gone with the volume. Capped.
    public var buildOutput: [String] = []
    /// The folder with earlier versions of files that a landing had replaced
    /// and that changed again before it could be taken back (Linux only).
    public var earlierVersions: String?

    public init(
        workspace: UUID,
        originalPath: String,
        volumePresent: Bool,
        discarded: [String],
        discardedCount: Int,
        retained: [String],
        retainedCount: Int,
        uncomparedCount: Int,
        truncated: Bool,
        retainedImage: String? = nil
    ) {
        self.retainedImage = retainedImage
        self.workspace = workspace
        self.originalPath = originalPath
        self.volumePresent = volumePresent
        self.discarded = discarded
        self.discardedCount = discardedCount
        self.retained = retained
        self.retainedCount = retainedCount
        self.uncomparedCount = uncomparedCount
        self.truncated = truncated
    }
}

/// Why abandonment refused to touch the workspace. Nothing was mutated.
public enum WorkspaceAbandonRefusal: Equatable, Sendable {
    /// A live or recovering owner holds the workspace.
    case live
    /// The workspace is clean, recoverable, or absent. Start or recover it instead.
    case notBlocked
    /// The host configuration directory is unavailable, so blocked state
    /// could not even be assessed. Distinct from `notBlocked`: the caller
    /// must repair the environment, not start the workspace.
    case configurationUnavailable
    /// Blocked, but the reason is one abandonment cannot resolve.
    case unsafeReason(WorkspaceRecoveryBlock.Reason)
    /// Ownership continuity is unverifiable. No live owner was proven either.
    case unprovenOwner
}

public enum WorkspaceAbandonOutcome: Equatable, Sendable {
    case abandoned(WorkspaceAbandonReport)
    case refused(WorkspaceAbandonRefusal)
    /// A reused step stopped for safety (`.some`), or IO failed (`.none`).
    /// Another attempt may proceed; every step is idempotent.
    case failed(WorkspaceRecoveryBlock.Reason?)
}

/// Reconstructs an incomplete protected workspace and reclaims it before a new one is created.
enum WorkspaceRecovery {
    static func snapshotURL(directory: URL, id: UUID) -> URL {
        directory
            .appendingPathComponent("workspace-snapshots", isDirectory: true)
            .appendingPathComponent(id.uuidString)
            .appendingPathExtension("json")
    }
}

#if os(macOS) || os(Linux)
import RVIsolationCore

extension WorkspaceRecovery {
    /// Read-only classification. Does not kill, unmount, or create a workspace.
    public static func assess(
        _ workspace: WorkingDirectory,
        lifecycleLog: URL
    ) -> WorkspaceRecoveryAssessment {
        guard let canonical = canonicalProject(workspace) else {
            return .blocked(WorkspaceRecoveryBlock(workspace: nil, reason: .corrupt))
        }
        if let claim = WorkspaceOwnerRegistry.current(canonical) {
            return assessment(for: claim, path: canonical, log: lifecycleLog)
        }
        switch history(canonicalPath: canonical, log: lifecycleLog) {
        case .unreadable, .corrupt:
            return .blocked(WorkspaceRecoveryBlock(workspace: nil, reason: .corrupt))
        case .torn:
            return .blocked(WorkspaceRecoveryBlock(workspace: nil, reason: .tornLog))
        case .clean:
            return .clean
        case .workspace(let workspace):
            return assessWorkspace(workspace)
        }
    }

    /// Reclaim one incomplete workspace. Does not open a replacement.
    public static func recover(
        _ workspace: WorkingDirectory,
        lifecycleLog: URL,
        runtimeLog: URL,
        fault: WorkspaceRecoveryFault? = nil
    ) -> WorkspaceRecoveryOutcome {
        guard let canonical = canonicalProject(workspace) else {
            return .blocked(WorkspaceRecoveryBlock(workspace: nil, reason: .corrupt))
        }
        if let claim = WorkspaceOwnerRegistry.current(canonical) {
            return outcome(for: claim, path: canonical, log: lifecycleLog)
        }
        switch history(canonicalPath: canonical, log: lifecycleLog) {
        case .unreadable, .corrupt:
            return .blocked(WorkspaceRecoveryBlock(workspace: nil, reason: .corrupt))
        case .torn:
            return .blocked(WorkspaceRecoveryBlock(workspace: nil, reason: .tornLog))
        case .clean:
            return .clean
        case .workspace:
            break
        }
        guard WorkspaceOwnerRegistry.beginOpening(canonical) else {
            return .liveOwner(nil)
        }
        defer { WorkspaceOwnerRegistry.cancelOpening(canonical) }
        switch reclaim(
            canonicalPath: canonical,
            lifecycleLog: lifecycleLog,
            runtimeLog: runtimeLog,
            fault: fault?.boundary,
            rotateWhenFinished: false
        ) {
        case .ready(let lock):
            lock.release()
            return .failed
        case .finished(let outcome):
            return outcome
        }
    }

    /// Abandon a blocked workspace: drop its volume without copying, restore
    /// the hidden saved tree, and close the journal so the path is usable.
    ///
    /// Phase gate for `abandon`: only `.publicationConflict` and
    /// `.missingVolume` leave the saved tree authoritative. Pure so the
    /// allowlist is unit-testable without a workspace. Nil proceeds.
    static func abandonPhaseRefusal(
        _ phase: WorkspaceReconstruction.Phase
    ) -> WorkspaceAbandonRefusal? {
        switch phase {
        case .blocked(.publicationConflict), .blocked(.missingVolume):
            return nil
        case .blocked(let reason):
            return .unsafeReason(reason)
        case .corrupt:
            return .unsafeReason(.corrupt)
        case .recoverable, .closed:
            return .notBlocked
        }
    }

    /// Only `.publicationConflict` and `.missingVolume` are abandonable: both
    /// leave the saved tree authoritative. Every other state refuses without
    /// mutating anything. Unlike `recover`, this never copies the volume onto
    /// the saved tree, so a tampered volume cannot pollute the restored
    /// original. The report lists what the volume held so the caller can show
    /// what was lost before this ran.
    public static func abandon(
        _ workspace: WorkingDirectory,
        lifecycleLog: URL,
        runtimeLog: URL
    ) -> WorkspaceAbandonOutcome {
        guard let canonical = canonicalProject(workspace) else {
            return .failed(nil)
        }
        if WorkspaceOwnerRegistry.current(canonical) != nil {
            return .refused(.live)
        }
        let reconstruction: WorkspaceReconstruction
        switch history(canonicalPath: canonical, log: lifecycleLog) {
        case .workspace(let workspace):
            reconstruction = workspace
        case .clean:
            return .refused(.notBlocked)
        case .torn:
            return .refused(.unsafeReason(.tornLog))
        case .unreadable, .corrupt:
            return .refused(.unsafeReason(.corrupt))
        }
        if let refusal = abandonPhaseRefusal(reconstruction.phase) {
            return .refused(refusal)
        }
        guard let identity = reconstruction.identity,
            identityUsable(identity),
            savedTreeRelationship(original: reconstruction.originalPath, identity: identity),
            reconstruction.protectedPath == protectedPath(reconstruction.originalPath, identity: identity)
        else {
            return .refused(.unprovenOwner)
        }
        guard WorkspaceOwnerRegistry.beginOpening(canonical) else {
            return .refused(.live)
        }
        defer { WorkspaceOwnerRegistry.cancelOpening(canonical) }
        switch WorkspaceOwnerLock.acquire(path: identity.lockPath, create: false) {
        case .busy:
            return .refused(.live)
        case .missing, .mismatched, .unavailable:
            return .refused(.unprovenOwner)
        case .acquired(let lock):
            defer { lock.release() }
            guard lock.matches(
                device: identity.lockDevice,
                inode: identity.lockInode,
                token: identity.ownerToken
            ) else {
                return .refused(.unprovenOwner)
            }
            return abandonLocked(
                reconstruction,
                identity: identity,
                lifecycleLog: lifecycleLog,
                runtimeLog: runtimeLog
            )
        }
    }

    private static func abandonLocked(
        _ workspace: WorkspaceReconstruction,
        identity: WorkspaceDurableIdentity,
        lifecycleLog: URL,
        runtimeLog: URL
    ) -> WorkspaceAbandonOutcome {
        var progress = Set(workspace.records.map(\.kind))
        guard var report = abandonReport(workspace, identity: identity) else { return .failed(nil) }
        guard mark(.recoveryBegan, workspace, log: lifecycleLog, progress: &progress) else {
            return .failed(nil)
        }
        var step = teardownChildren(workspace, runtimeLog: runtimeLog, log: lifecycleLog, progress: &progress)
        if step == .done {
            step = dropCopy(workspace, identity: identity, log: lifecycleLog, progress: &progress, report: &report)
        }
        switch step {
        case .done: break
        case .blocked(let reason): return .failed(reason)
        case .failed: return .failed(nil)
        }
        guard cleanupOwnedFiles(identity) else { return .failed(nil) }
        guard mark(.closed, workspace, log: lifecycleLog, progress: &progress) else { return .failed(nil) }
        return .abandoned(report)
    }

    /// Serialize creation for `canonicalPath` and recover an orphan first.
    ///
    /// On success the caller holds the project lock and the in-process opening
    /// claim, and must either adopt them or cancel them.
    static func admit(
        canonicalPath: String,
        lifecycleLog: URL,
        runtimeLog: URL
    ) -> Result<WorkspaceOwnerLock, WorkspaceSessionError> {
        if let claim = WorkspaceOwnerRegistry.current(canonicalPath) {
            return .failure(sessionError(outcome(for: claim, path: canonicalPath, log: lifecycleLog)))
        }
        guard WorkspaceOwnerRegistry.beginOpening(canonicalPath) else {
            return .failure(.ownedByLiveProcess(nil))
        }
        switch reclaim(
            canonicalPath: canonicalPath,
            lifecycleLog: lifecycleLog,
            runtimeLog: runtimeLog,
            fault: nil,
            rotateWhenFinished: true
        ) {
        case .ready(let lock):
            return .success(lock)
        case .finished(let outcome):
            WorkspaceOwnerRegistry.cancelOpening(canonicalPath)
            return .failure(sessionError(outcome))
        }
    }

    private enum Admission {
        case ready(WorkspaceOwnerLock)
        case finished(WorkspaceRecoveryOutcome)
    }

    private static func reclaim(
        canonicalPath: String,
        lifecycleLog: URL,
        runtimeLog: URL,
        fault: WorkspaceRecoveryFault.Boundary?,
        rotateWhenFinished: Bool
    ) -> Admission {
        switch history(canonicalPath: canonicalPath, log: lifecycleLog) {
        case .unreadable, .corrupt:
            return .finished(.blocked(WorkspaceRecoveryBlock(workspace: nil, reason: .corrupt)))
        case .torn:
            return .finished(.blocked(WorkspaceRecoveryBlock(workspace: nil, reason: .tornLog)))
        case .clean:
            return prepareFreshLock(
                canonicalPath: canonicalPath,
                directory: lifecycleLog.deletingLastPathComponent(),
                lifecycleLog: lifecycleLog,
                runtimeLog: runtimeLog
            )
        case .workspace(let workspace):
            return reclaimWorkspace(
                workspace,
                canonicalPath: canonicalPath,
                lifecycleLog: lifecycleLog,
                runtimeLog: runtimeLog,
                fault: fault,
                rotateWhenFinished: rotateWhenFinished
            )
        }
    }

    private static func prepareFreshLock(
        canonicalPath: String,
        directory: URL,
        lifecycleLog: URL,
        runtimeLog: URL
    ) -> Admission {
        let path = WorkspaceOwnerLock.gatePath(directory: directory, canonicalProject: canonicalPath)
        switch WorkspaceOwnerLock.acquire(path: path, create: true) {
        case .busy:
            return .finished(.liveOwner(nil))
        case .missing, .mismatched, .unavailable:
            return .finished(.failed)
        case .acquired(let lock):
            switch history(canonicalPath: canonicalPath, log: lifecycleLog) {
            case .clean:
                guard lock.replaceToken(UUID()) else {
                    lock.release()
                    return .finished(.failed)
                }
                return .ready(lock)
            case .workspace(let workspace):
                lock.release()
                return reclaimWorkspace(
                    workspace,
                    canonicalPath: canonicalPath,
                    lifecycleLog: lifecycleLog,
                    runtimeLog: runtimeLog,
                    fault: nil,
                    rotateWhenFinished: true
                )
            case .unreadable, .corrupt:
                lock.release()
                return .finished(.blocked(WorkspaceRecoveryBlock(workspace: nil, reason: .corrupt)))
            case .torn:
                lock.release()
                return .finished(.blocked(WorkspaceRecoveryBlock(workspace: nil, reason: .tornLog)))
            }
        }
    }

    private static func reclaimWorkspace(
        _ workspace: WorkspaceReconstruction,
        canonicalPath: String,
        lifecycleLog: URL,
        runtimeLog: URL,
        fault: WorkspaceRecoveryFault.Boundary?,
        rotateWhenFinished: Bool
    ) -> Admission {
        guard let identity = workspace.identity else {
            let outcome = block(workspace, reason: .ambiguousOwnership, log: lifecycleLog, write: true)
            return .finished(outcome)
        }
        guard identity.lockPath.isEmpty == false else {
            return .finished(block(workspace, reason: .ambiguousOwnership, log: lifecycleLog, write: true))
        }
        switch WorkspaceOwnerLock.acquire(path: identity.lockPath, create: false) {
        case .busy:
            return .finished(busyOutcome(workspace))
        case .missing, .mismatched, .unavailable:
            return .finished(block(workspace, reason: .ambiguousOwnership, log: lifecycleLog, write: true))
        case .acquired(let lock):
            guard lock.matches(
                device: identity.lockDevice,
                inode: identity.lockInode,
                token: identity.ownerToken
            ) else {
                lock.release()
                return .finished(block(workspace, reason: .ambiguousOwnership, log: lifecycleLog, write: true))
            }
            let outcome = perform(
                workspace,
                lifecycleLog: lifecycleLog,
                runtimeLog: runtimeLog,
                fault: fault
            )
            switch outcome {
            case .recovered where rotateWhenFinished:
                guard lock.replaceToken(UUID()) else {
                    lock.release()
                    return .finished(.failed)
                }
                return .ready(lock)
            case .recovered:
                lock.release()
                return .finished(outcome)
            default:
                lock.release()
                return .finished(outcome)
            }
        }
    }

    private static func perform(
        _ workspace: WorkspaceReconstruction,
        lifecycleLog: URL,
        runtimeLog: URL,
        fault: WorkspaceRecoveryFault.Boundary?
    ) -> WorkspaceRecoveryOutcome {
        switch workspace.phase {
        case .corrupt:
            return .blocked(WorkspaceRecoveryBlock(workspace: workspace.id, reason: .corrupt))
        case .blocked(let reason):
            return .blocked(WorkspaceRecoveryBlock(workspace: workspace.id, reason: reason))
        case .closed:
            if has(.closed, workspace) == false {
                guard append(.closed, workspace, to: lifecycleLog) else { return .failed }
            }
            return .recovered(workspace.id)
        case .recoverable:
            break
        }
        guard let identity = workspace.identity else {
            return block(workspace, reason: .ambiguousOwnership, log: lifecycleLog, write: true)
        }
        guard savedTreeRelationship(original: workspace.originalPath, identity: identity),
            workspace.protectedPath == protectedPath(workspace.originalPath, identity: identity)
        else {
            return block(workspace, reason: .ambiguousSavedTree, log: lifecycleLog, write: true)
        }
        guard identityUsable(identity) else {
            return block(workspace, reason: .ambiguousOwnership, log: lifecycleLog, write: true)
        }
        var progress = Set(workspace.records.map(\.kind))
        guard mark(.recoveryBegan, workspace, log: lifecycleLog, progress: &progress) else { return .failed }

        switch teardownChildren(workspace, runtimeLog: runtimeLog, log: lifecycleLog, progress: &progress) {
        case .done:
            break
        case .blocked(let reason):
            return block(workspace, reason: reason, log: lifecycleLog, write: true)
        case .failed:
            return .failed
        }
        if fault == .afterChildTeardown { return .interrupted(.afterChildTeardown) }

        if let outcome = giveBack(
            workspace, identity: identity, log: lifecycleLog, progress: &progress, fault: fault)
        {
            return outcome
        }
        guard cleanupOwnedFiles(identity) else { return .failed }
        if fault == .beforeTerminalAppend { return .interrupted(.beforeTerminalAppend) }
        guard mark(.recoveryCompleted, workspace, log: lifecycleLog, progress: &progress) else { return .failed }
        guard mark(.closed, workspace, log: lifecycleLog, progress: &progress) else { return .failed }
        return .recovered(workspace.id)
    }

    enum Step: Equatable {
        case done
        case blocked(WorkspaceRecoveryBlock.Reason)
        case failed
    }

    private static func teardownChildren(
        _ workspace: WorkspaceReconstruction,
        runtimeLog: URL,
        log: URL,
        progress: inout Set<WorkspaceLifecycleRecord.Kind>
    ) -> Step {
        if workspace.malformedGroup {
            return .blocked(.unprovenProcess)
        }
        let accounted = Set(
            workspace.records.compactMap { record -> UUID? in
                switch record.kind {
                case .runtimeStarted, .runtimeEnded:
                    return record.runtime
                default:
                    return nil
                }
            }
        )
        let sessions = RuntimeSessionLog.records(at: runtimeLog).filter { $0.workspaceSession == workspace.id }
        if sessions.contains(where: { accounted.contains($0.id) == false }) {
            return .blocked(.unprovenProcess)
        }
        let lighter = Set(sessions.filter { $0.backend == RuntimeIsolationBackend.landlock.rawValue }.map(\.id))
        for group in workspace.groups {
            // Its helper saw rv go and is ending the box. Only it finds a
            // program that left the group.
            if lighter.contains(group.runtime) {
                ProcessGroupRecovery.waitForEnd(group, limit: AgentCageEnd.limit)
            }
            switch ProcessGroupRecovery.terminate(group) {
            case .success:
                break
            case .failure(.queryFailed):
                return .failed
            case .failure(.refusedIdentity):
                return .blocked(.unprovenProcess)
            }
        }
        guard mark(.childTeardownCompleted, workspace, log: log, progress: &progress) else { return .failed }
        return .done
    }

    private static func cleanupOwnedFiles(_ identity: WorkspaceDurableIdentity) -> Bool {
        let image = removeOwnedFile(
            path: identity.imagePath,
            device: identity.imageDevice,
            inode: identity.imageInode
        )
        let snapshot = removeOwnedFile(
            path: identity.snapshotPath,
            device: identity.snapshotDevice,
            inode: identity.snapshotInode
        )
        return image && snapshot
    }

    private static func assessWorkspace(
        _ workspace: WorkspaceReconstruction
    ) -> WorkspaceRecoveryAssessment {
        switch workspace.phase {
        case .corrupt:
            return .blocked(WorkspaceRecoveryBlock(workspace: workspace.id, reason: .corrupt))
        case .blocked(let reason):
            return .blocked(WorkspaceRecoveryBlock(workspace: workspace.id, reason: reason))
        case .closed:
            return .clean
        case .recoverable:
            break
        }
        guard let identity = workspace.identity,
            identityUsable(identity),
            savedTreeRelationship(original: workspace.originalPath, identity: identity)
        else {
            return .blocked(WorkspaceRecoveryBlock(workspace: workspace.id, reason: .ambiguousOwnership))
        }
        switch WorkspaceOwnerLock.acquire(path: identity.lockPath, create: false) {
        case .busy:
            return busyAssessment(workspace)
        case .missing, .mismatched, .unavailable:
            return .blocked(WorkspaceRecoveryBlock(workspace: workspace.id, reason: .ambiguousOwnership))
        case .acquired(let lock):
            let matches = lock.matches(
                device: identity.lockDevice,
                inode: identity.lockInode,
                token: identity.ownerToken
            )
            lock.release()
            if matches == false {
                return .blocked(WorkspaceRecoveryBlock(workspace: workspace.id, reason: .ambiguousOwnership))
            }
            return .orphaned(workspace.id)
        }
    }

    /// Whether a busy lock is held by a recovery that already began (the
    /// journal is the arbiter) or by an unknown live owner. One question,
    /// answered once and mapped by each caller's return type.
    private static func busyRecoveryBegan(_ workspace: WorkspaceReconstruction) -> Bool {
        workspace.records.contains { $0.kind == .recoveryBegan }
    }

    private static func busyAssessment(
        _ workspace: WorkspaceReconstruction
    ) -> WorkspaceRecoveryAssessment {
        busyRecoveryBegan(workspace) ? .recoveryInProgress(workspace.id) : .liveOwner(workspace.id)
    }

    private static func busyOutcome(_ workspace: WorkspaceReconstruction) -> WorkspaceRecoveryOutcome {
        busyRecoveryBegan(workspace) ? .recoveryInProgress(workspace.id) : .liveOwner(workspace.id)
    }

    static func block(
        _ workspace: WorkspaceReconstruction,
        reason: WorkspaceRecoveryBlock.Reason,
        log: URL,
        write: Bool
    ) -> WorkspaceRecoveryOutcome {
        let recorded = workspace.records.contains {
            $0.kind == .recoveryBlocked && $0.blockReason == reason.rawValue
        }
        if write, recorded == false {
            guard append(.recoveryBlocked, workspace, to: log, reason: reason.rawValue) else {
                return .failed
            }
        }
        return .blocked(WorkspaceRecoveryBlock(workspace: workspace.id, reason: reason))
    }

    private static func has(
        _ kind: WorkspaceLifecycleRecord.Kind,
        _ workspace: WorkspaceReconstruction
    ) -> Bool {
        workspace.records.contains { $0.kind == kind }
    }

    @discardableResult
    static func mark(
        _ kind: WorkspaceLifecycleRecord.Kind,
        _ workspace: WorkspaceReconstruction,
        log: URL,
        progress: inout Set<WorkspaceLifecycleRecord.Kind>
    ) -> Bool {
        if progress.contains(kind) { return true }
        guard append(kind, workspace, to: log) else { return false }
        progress.insert(kind)
        return true
    }

    private static func append(
        _ kind: WorkspaceLifecycleRecord.Kind,
        _ workspace: WorkspaceReconstruction,
        to url: URL,
        reason: String? = nil
    ) -> Bool {
        let record = WorkspaceLifecycleRecord(
            kind: kind,
            workspace: workspace.id,
            originalPath: workspace.originalPath,
            protectedPath: workspace.protectedPath,
            volumeDevice: workspace.identity?.volumeDevice ?? workspace.records.first?.volumeDevice,
            disk: workspace.identity?.disk ?? workspace.records.first?.disk,
            runtime: nil,
            recordedAt: Date(),
            identity: workspace.identity,
            blockReason: reason
        )
        guard case .success = WorkspaceLifecycleLog.append(record, to: url) else { return false }
        return true
    }

    private static func sessionError(_ outcome: WorkspaceRecoveryOutcome) -> WorkspaceSessionError {
        switch outcome {
        case .liveOwner(let id):
            return .ownedByLiveProcess(id)
        case .recoveryInProgress(let id):
            return .recoveryInProgress(id)
        case .blocked(let block):
            return .unresolvedWorkspace(block)
        case .clean, .recovered, .interrupted:
            return .apply(.workspaceInodeBoundaryFailed)
        case .failed:
            return .cleanupFailed(.workspaceInodeBoundaryFailed)
        }
    }

    private static func outcome(
        for claim: WorkspaceOwnerRegistry.Claim,
        path: String,
        log: URL
    ) -> WorkspaceRecoveryOutcome {
        switch claim {
        case .owner(let id):
            return .liveOwner(id)
        case .opening:
            if case .workspace(let workspace) = history(canonicalPath: path, log: log),
                busyRecoveryBegan(workspace)
            {
                return .recoveryInProgress(workspace.id)
            }
            return .liveOwner(nil)
        }
    }

    private static func assessment(
        for claim: WorkspaceOwnerRegistry.Claim,
        path: String,
        log: URL
    ) -> WorkspaceRecoveryAssessment {
        switch outcome(for: claim, path: path, log: log) {
        case .liveOwner(let id):
            return .liveOwner(id)
        case .recoveryInProgress(let id):
            return .recoveryInProgress(id)
        case .blocked(let block):
            return .blocked(block)
        case .clean, .recovered, .interrupted, .failed:
            return .liveOwner(nil)
        }
    }

    private static func canonicalProject(_ workspace: WorkingDirectory) -> String? {
        switch existingResolvedWorkspacePath(workspace) {
        case .success(let path):
            return path
        case .failure:
            guard workspace.rawValue.hasPrefix("/"), workspace.rawValue.contains("\0") == false else {
                return nil
            }
            return workspace.rawValue
        }
    }

    private enum History {
        case unreadable
        case corrupt
        case torn
        case clean
        case workspace(WorkspaceReconstruction)
    }

    private static func history(canonicalPath: String, log: URL) -> History {
        switch WorkspaceLifecycleLog.load(at: log) {
        case .unreadable:
            return .unreadable
        case .missing:
            return .clean
        case .decoded(let read):
            if read.interiorCorruption { return .corrupt }
            let matching = reconstruct(read.records).filter { sameProject($0.originalPath, canonicalPath) }
            let open = matching.filter { $0.phase != .closed }
            if open.count > 1 { return .corrupt }
            if let workspace = open.first { return .workspace(onTodaysDisks(workspace)) }
            if read.tornTrailing { return .torn }
            return .clean
        }
    }

    private static func sameProject(_ recorded: String, _ canonical: String) -> Bool {
        if recorded == canonical { return true }
        if let resolved = posixRealpath(recorded), resolved == canonical { return true }
        return false
    }
}

extension WorkspaceRecovery {
    typealias WorkspaceReconstruction = WorkspaceSessionLifecycle.WorkspaceReconstruction

    static func reconstruct(
        _ records: [WorkspaceLifecycleRecord]
    ) -> [WorkspaceReconstruction] {
        WorkspaceSessionLifecycle.reconstruct(records)
    }

    static func removeOwnedFile(path: String?, device: UInt64?, inode: UInt64?) -> Bool {
        guard let path, let device, let inode else { return true }
        return diskImageRemoveOwnedRegular(path: path, device: device, inode: inode)
    }

    static func writeExclusiveFile(
        _ data: Data,
        to url: URL
    ) -> Result<(device: UInt64, inode: UInt64), IsolationApplyError> {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return .failure(.sessionRecordFailed)
        }
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        let fd = temporary.path.withCString { open($0, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600) }
        guard fd >= 0 else { return .failure(.sessionRecordFailed) }
        var failed = false
        let bytes = [UInt8](data)
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return -1 }
                return write(fd, base.advanced(by: offset), bytes.count - offset)
            }
            if count > 0 {
                offset += count
                continue
            }
            if count < 0, errno == EINTR { continue }
            failed = true
            break
        }
        if failed == false, fsync(fd) != 0 { failed = true }
        close(fd)
        if failed {
            _ = temporary.path.withCString { unlink($0) }
            return .failure(.sessionRecordFailed)
        }
        let renamed = temporary.path.withCString { from in
            url.path.withCString { to in
                rename(from, to) == 0
            }
        }
        guard renamed else {
            _ = temporary.path.withCString { unlink($0) }
            return .failure(.sessionRecordFailed)
        }
        let final = url.path.withCString { open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW) }
        guard final >= 0 else { return .failure(.sessionRecordFailed) }
        defer { close(final) }
        if fsync(final) != 0 { return .failure(.sessionRecordFailed) }
        var status = stat()
        guard fstat(final, &status) == 0 else { return .failure(.sessionRecordFailed) }
        let parent = directory.path.withCString { open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        if parent >= 0 {
            _ = fsync(parent)
            close(parent)
        }
        return .success((device: UInt64(status.st_dev), inode: UInt64(status.st_ino)))
    }
}
#endif
