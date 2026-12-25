#if os(macOS)
import Foundation
import RVDomain
import RVIsolationCore

// Recovery's own steps on the Mac, where a workspace is a volume mounted over
// the project and the project's own folder is hidden beside it.
extension WorkspaceRecovery {
    /// The path the workspace's commands worked at: the project's, which the
    /// volume covers.
    static func protectedPath(_ original: String, identity: WorkspaceDurableIdentity) -> String { original }

    /// A disk keeps its number for as long as rv needs it to.
    static func onTodaysDisks(_ workspace: WorkspaceReconstruction) -> WorkspaceReconstruction { workspace }

    /// Publish, detach, restore. Nil once all three are done.
    static func giveBack(
        _ workspace: WorkspaceReconstruction,
        identity: WorkspaceDurableIdentity,
        log lifecycleLog: URL,
        progress: inout Set<WorkspaceLifecycleRecord.Kind>,
        fault: WorkspaceRecoveryFault.Boundary?
    ) -> WorkspaceRecoveryOutcome? {
        switch advance(.publish, workspace, identity: identity, log: lifecycleLog, progress: &progress) {
        case .done:
            break
        case .blocked(let reason):
            return block(workspace, reason: reason, log: lifecycleLog, write: true)
        case .failed:
            return .failed
        }
        if fault == .afterPublish { return .interrupted(.afterPublish) }

        switch advance(.detach, workspace, identity: identity, log: lifecycleLog, progress: &progress) {
        case .done:
            break
        case .blocked(let reason):
            return block(workspace, reason: reason, log: lifecycleLog, write: true)
        case .failed:
            return .failed
        }
        if fault == .afterUnmount { return .interrupted(.afterUnmount) }

        switch advance(.restore, workspace, identity: identity, log: lifecycleLog, progress: &progress) {
        case .done:
            break
        case .blocked(let reason):
            return block(workspace, reason: reason, log: lifecycleLog, write: true)
        case .failed:
            return .failed
        }
        if fault == .afterOriginalRestoration { return .interrupted(.afterOriginalRestoration) }
        return nil
    }

    /// Completeness check → one mount observation → pure decision → act → mark.
    ///
    /// The observation stays immediately before the action it guards, and the
    /// step's completion is recorded only after that action succeeds.
    private static func advance(
        _ step: WorkspaceSessionLifecycle.TeardownStep,
        _ workspace: WorkspaceReconstruction,
        identity: WorkspaceDurableIdentity,
        log: URL,
        progress: inout Set<WorkspaceLifecycleRecord.Kind>
    ) -> Step {
        if WorkspaceSessionLifecycle.isComplete(step, progress: progress) {
            return .done
        }
        let observation = workspaceMountObservation(identity: identity, project: workspace.originalPath)
        switch WorkspaceRecoveryPlan.decide(step: step, progress: progress, observation: observation) {
        case .done:
            return .done
        case .blocked(let reason):
            return .blocked(reason)
        case .failed:
            return .failed
        case .markComplete:
            break
        case .act(let action):
            let outcome = execute(action, workspace, identity: identity)
            guard case .done = outcome else { return outcome }
        }
        guard mark(WorkspaceRecoveryPlan.completion(of: step), workspace, log: log, progress: &progress) else {
            return .failed
        }
        return .done
    }

    /// Performs one admitted recovery action; `.done` means it succeeded.
    private static func execute(
        _ action: RecoveryAction,
        _ workspace: WorkspaceReconstruction,
        identity: WorkspaceDurableIdentity
    ) -> Step {
        switch action {
        case .publishOwnedMount:
            guard let boundary = reattached(workspace, identity: identity) else { return .failed }
            guard case .success = boundary.preflightPublish() else { return .blocked(.publicationConflict) }
            guard case .success = boundary.publishPreservingMount() else { return .failed }
        case .detachOwnedMount:
            guard let boundary = reattached(workspace, identity: identity),
                case .success = boundary.detachOwnedMount()
            else { return .failed }
        case .removeOwnedImage:
            guard removeOwnedFile(
                path: identity.imagePath,
                device: identity.imageDevice,
                inode: identity.imageInode
            ) else { return .failed }
        case .restoreHiddenOriginal:
            guard case .success = WorkspaceInodeBoundary.restoreHiddenOriginal(
                project: workspace.originalPath,
                identity: identity
            ) else { return .failed }
        }
        return .done
    }

    /// The workspace's volume, taken up again where its host left it.
    private static func reattached(
        _ workspace: WorkspaceReconstruction, identity: WorkspaceDurableIdentity
    ) -> WorkspaceInodeBoundary? {
        guard case .success(let snapshot) = loadSnapshot(identity),
            case .success(let boundary) = WorkspaceInodeBoundary.reattach(
                project: workspace.originalPath, identity: identity, snapshot: snapshot)
        else { return nil }
        return boundary
    }

    // MARK: Abandon

    /// What the volume holds that the saved tree does not. Nil when it can't
    /// be read. Changes nothing.
    static func abandonReport(
        _ workspace: WorkspaceReconstruction, identity: WorkspaceDurableIdentity
    ) -> WorkspaceAbandonReport? {
        let observation = workspaceMountObservation(identity: identity, project: workspace.originalPath)
        var diff = WorkspaceVolumeDiff.empty
        if observation == .ownedMount {
            guard
                let compared = WorkspaceVolumeDiffer.compare(
                    volumeRoot: workspace.originalPath,
                    volumeDevice: identity.volumeDevice,
                    savedRoot: identity.savedPath,
                    savedDevice: identity.savedDevice
                )
            else {
                return nil
            }
            diff = compared
        }
        var report = WorkspaceAbandonReport(
            workspace: workspace.id,
            originalPath: workspace.originalPath,
            volumePresent: observation == .ownedMount,
            discarded: diff.discarded,
            discardedCount: diff.discardedCount,
            retained: diff.retained,
            retainedCount: diff.retainedCount,
            uncomparedCount: diff.uncomparedCount,
            truncated: diff.truncated
        )
        report.buildOutput = diff.buildOutput
        return report
    }

    /// Unmounts the volume, sets its image aside and puts the saved tree back.
    static func dropCopy(
        _ workspace: WorkspaceReconstruction,
        identity: WorkspaceDurableIdentity,
        log lifecycleLog: URL,
        progress: inout Set<WorkspaceLifecycleRecord.Kind>,
        report: inout WorkspaceAbandonReport
    ) -> Step {
        switch advance(.detach, workspace, identity: identity, log: lifecycleLog, progress: &progress) {
        case .done:
            break
        case .blocked(let reason):
            return .blocked(reason)
        case .failed:
            return .failed
        }
        // The volume was never published, so its image (still present after
        // a logout, reboot, or host SIGTERM) is the only copy of the agent's
        // work. Keep it under a name nothing sweeps before restore and
        // cleanup would unlink it.
        if WorkspaceSessionLifecycle.isComplete(.publish, progress: progress) == false {
            switch retainUnpublishedImage(identity) {
            case .kept(let path):
                report.retainedImage = path
            case .nothingToKeep:
                break
            case .failed:
                return .failed
            }
        }
        switch advance(.restore, workspace, identity: identity, log: lifecycleLog, progress: &progress) {
        case .done:
            break
        case .blocked(let reason):
            return .blocked(reason)
        case .failed:
            return .failed
        }
        return .done
    }

    private enum UnpublishedImage {
        case kept(String)
        case nothingToKeep
        case failed
    }

    /// Move the recorded image aside so restore and cleanup cannot unlink
    /// it. A missing or replaced image has nothing to keep. A move that
    /// could not finish fails the abandon, which never falls back to
    /// deleting the work.
    private static func retainUnpublishedImage(_ identity: WorkspaceDurableIdentity) -> UnpublishedImage {
        guard let imagePath = identity.imagePath else { return .nothingToKeep }
        switch retainRejectedImage(imagePath, device: identity.imageDevice, inode: identity.imageInode) {
        case .retained(let path):
            return .kept(path)
        case .notOurs:
            return .nothingToKeep
        case .stopped, .left:
            return .failed
        }
    }

    // MARK: What rv recorded

    static func savedTreeRelationship(
        original: String,
        identity: WorkspaceDurableIdentity
    ) -> Bool {
        let parent = (original as NSString).deletingLastPathComponent
        let savedParent = (identity.savedPath as NSString).deletingLastPathComponent
        let savedName = (identity.savedPath as NSString).lastPathComponent
        let quarantineParent = (identity.quarantinePath as NSString).deletingLastPathComponent
        let quarantineName = (identity.quarantinePath as NSString).lastPathComponent
        return parent == savedParent
            && parent == quarantineParent
            && savedName.hasPrefix(".rv-saved-")
            && quarantineName.hasPrefix(".rv-quarantine-")
            && identity.savedPath != original
            && identity.quarantinePath != original
            && identity.savedPath != identity.quarantinePath
    }

    static func identityUsable(_ identity: WorkspaceDurableIdentity) -> Bool {
        identity.savedPath.hasPrefix("/")
            && identity.lockPath.hasPrefix("/")
            && identity.snapshotPath.hasPrefix("/")
            && identity.disk.hasPrefix("/dev/")
            && identity.mountSource.isEmpty == false
            && identity.volumeDevice != 0
            && identity.ownerToken.uuidString.isEmpty == false
    }

    private static func workspaceMountObservation(
        identity: WorkspaceDurableIdentity,
        project: String
    ) -> WorkspaceMountObservation {
        RVIsolationMount.observe(
            project: project,
            savedPath: identity.savedPath,
            savedDevice: identity.savedDevice,
            savedInode: identity.savedInode,
            volumeDevice: identity.volumeDevice,
            mountSource: identity.mountSource
        )
    }

    static func writeSnapshot(
        _ snapshot: [String: WorkspaceInodeStamp],
        to url: URL
    ) -> Result<(device: UInt64, inode: UInt64), IsolationApplyError> {
        let entries = snapshot.keys.sorted().map { path in
            let stamp = snapshot[path]
            return SnapshotFile.Entry(
                path: path,
                device: stamp?.device ?? 0,
                inode: stamp?.inode ?? 0,
                linkCount: stamp?.linkCount ?? 0,
                kind: kindName(stamp?.kind)
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(SnapshotFile(entries: entries)) else {
            return .failure(.sessionRecordFailed)
        }
        return writeExclusiveFile(data, to: url)
    }

    private static func loadSnapshot(
        _ identity: WorkspaceDurableIdentity
    ) -> Result<[String: WorkspaceInodeStamp], IsolationApplyError> {
        switch diskImageObservePath(identity.snapshotPath) {
        case .stopped, .missing:
            return .failure(.workspaceInodeBoundaryFailed)
        case .value(let snapshot):
            guard snapshot.device == identity.snapshotDevice,
                snapshot.inode == identity.snapshotInode,
                (snapshot.mode & S_IFMT) == S_IFREG
            else {
                return .failure(.workspaceInodeBoundaryFailed)
            }
        }
        guard let data = diskImageReadWholeFileWithinCopyClock(identity.snapshotPath),
            let file = try? JSONDecoder().decode(SnapshotFile.self, from: data)
        else {
            return .failure(.workspaceInodeBoundaryFailed)
        }
        var snapshot: [String: WorkspaceInodeStamp] = [:]
        for entry in file.entries {
            guard let kind = kind(entry.kind), snapshot[entry.path] == nil else {
                return .failure(.workspaceInodeBoundaryFailed)
            }
            snapshot[entry.path] = WorkspaceInodeStamp(
                device: entry.device,
                inode: entry.inode,
                linkCount: entry.linkCount,
                kind: kind
            )
        }
        return .success(snapshot)
    }

    private struct SnapshotFile: Codable {
        struct Entry: Codable {
            var path: String
            var device: UInt64
            var inode: UInt64
            var linkCount: UInt64
            var kind: String
        }

        var entries: [Entry]
    }

    private static func kindName(_ kind: WorkspaceInodeStamp.Kind?) -> String {
        switch kind {
        case .directory:
            return "directory"
        case .regular:
            return "regular"
        case .symlink:
            return "symlink"
        case nil:
            return ""
        }
    }

    private static func kind(_ name: String) -> WorkspaceInodeStamp.Kind? {
        switch name {
        case "directory":
            return .directory
        case "regular":
            return .regular
        case "symlink":
            return .symlink
        default:
            return nil
        }
    }
}

enum RVIsolationMount {
    static func observe(
        project: String,
        savedPath: String,
        savedDevice: UInt64,
        savedInode: UInt64,
        volumeDevice: UInt64,
        mountSource: String
    ) -> WorkspaceMountObservation {
        let savedRead = diskImageObservePath(savedPath)
        let projectRead = diskImageObservePath(project)
        if case .stopped = savedRead { return .ambiguous }
        if case .stopped = projectRead { return .ambiguous }
        let saved = workspaceIdentity(savedRead)
        let projectIdentity = workspaceIdentity(projectRead)
        let facts = workspaceMountFacts(project)
        let savedMatches = saved?.device == savedDevice && saved?.inode == savedInode && saved?.isDirectory == true
        let projectIsSaved = projectIdentity?.device == savedDevice
            && projectIdentity?.inode == savedInode
            && projectIdentity?.isDirectory == true
        let ownedDevice = projectIdentity?.device == volumeDevice
        let ownedSource = facts?.source == mountSource
        guard let projectCanonical = canonicalPathOrRaw(project) else { return .ambiguous }
        let pointCanonical: String?
        if let facts {
            guard let point = canonicalPathOrRaw(facts.point) else { return .ambiguous }
            pointCanonical = point
        } else {
            pointCanonical = nil
        }
        let mountedHere = pointCanonical == projectCanonical
        if ownedDevice && ownedSource {
            return savedMatches ? .ownedMount : .savedTreeMismatch
        }
        // On the volume device but mount facts unavailable (clock-skipped
        // statfs): the mount may still be ours. Calling it missing would
        // mark mount cleanup complete without detaching.
        if ownedDevice && facts == nil {
            return .ambiguous
        }
        if mountedHere {
            return .unrelatedMount
        }
        if projectIsSaved && saved == nil {
            return .originalRestored
        }
        if savedMatches {
            return .missingMount
        }
        if saved != nil {
            return .savedTreeMismatch
        }
        return .ambiguous
    }
}

private func workspaceIdentity(_ observation: DiskImagePathObservation) -> WorkspacePathIdentity? {
    guard case let .value(snapshot) = observation else { return nil }
    return WorkspacePathIdentity(
        device: snapshot.device,
        inode: snapshot.inode,
        isDirectory: (snapshot.mode & S_IFMT) == S_IFDIR
    )
}

/// `.stopped` is nil so the caller does not treat an unfinished `realpath`
/// as the raw path. A finished failure keeps the raw path.
private func canonicalPathOrRaw(_ path: String) -> String? {
    switch posixRealpathRead(path) {
    case .stopped:
        return nil
    case .path(let resolved):
        return resolved
    case .unresolved:
        return path
    }
}
#endif
