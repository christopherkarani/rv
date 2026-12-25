#if os(Linux)
import Foundation
import Glibc
import RVDomain
import RVIsolationCore

// Recovery's own steps on Linux, where a workspace is a private copy and the
// project stayed in its place (`ProjectCopyRecovery`).
extension WorkspaceRecovery {
    /// The path the workspace's commands worked at: the copy's.
    static func protectedPath(_ original: String, identity: WorkspaceDurableIdentity) -> String? { identity.copy?.path }

    /// A disk may have another number each time it is mounted, so the ones on
    /// record say nothing. The lock's own token, the inodes and the copy's
    /// time of birth say whose the files are.
    static func onTodaysDisks(_ workspace: WorkspaceReconstruction) -> WorkspaceReconstruction {
        var today = workspace
        func disk(_ path: String) -> UInt64? { ProjectTree.info(path, in: AT_FDCWD).map { UInt64($0.st_dev) } }
        if let lock = workspace.identity.flatMap({ disk($0.lockPath) }) { today.identity?.lockDevice = lock }
        if let snapshot = workspace.identity.flatMap({ disk($0.snapshotPath) }) {
            today.identity?.snapshotDevice = snapshot
        }
        return today
    }

    static func savedTreeRelationship(original: String, identity: WorkspaceDurableIdentity) -> Bool {
        identity.savedPath == original && settlement(original, identity)?.isOurs == true
    }

    static func identityUsable(_ identity: WorkspaceDurableIdentity) -> Bool {
        identity.lockPath.hasPrefix("/") && identity.snapshotPath.hasPrefix("/") && identity.copy != nil
    }

    private static func settlement(_ original: String, _ identity: WorkspaceDurableIdentity) -> ProjectCopyRecovery? {
        identity.copy.map {
            ProjectCopyRecovery(
                project: original, copy: $0, snapshotPath: identity.snapshotPath,
                snapshotInode: identity.snapshotInode)
        }
    }

    /// Takes back a landing that was cut short, then settles the copy. Nil
    /// once both are done.
    static func giveBack(
        _ workspace: WorkspaceReconstruction,
        identity: WorkspaceDurableIdentity,
        log: URL,
        progress: inout Set<WorkspaceLifecycleRecord.Kind>,
        fault: WorkspaceRecoveryFault.Boundary?
    ) -> WorkspaceRecoveryOutcome? {
        guard let settlement = settlement(workspace.originalPath, identity) else { return .failed }
        let landing = settlement.takeBackLanding(leavingChanged: false)
        switch landing {
        case .none, .takenBack: break
        case .changedSince: return block(workspace, reason: .publicationConflict, log: log, write: true)
        case .failed: return .failed
        }
        if fault == .afterPublish { return .interrupted(.afterPublish) }
        guard takeLastWork(settlement, log: log) else { return .failed }
        let settled = settlement.settleCopy(unlanded: settlement.unlanded())
        guard settled != .failed else { return .failed }
        BoxVMEnding.isOver(configDirectory: log.deletingLastPathComponent(), project: workspace.originalPath)
        guard mark(.originalRestored, workspace, log: log, progress: &progress) else { return .failed }
        if let notice = notice(landing, settled) { HostNotice.tell(notice) }
        if fault == .afterOriginalRestoration { return .interrupted(.afterOriginalRestoration) }
        return nil
    }

    /// A command that outlived its host leaves its work in the box's VM: into
    /// the copy with it, while the copy is there. False when the VM does not
    /// go, or another rv is at its work.
    private static func takeLastWork(_ settlement: ProjectCopyRecovery, log: URL) -> Bool {
        let configuration = log.deletingLastPathComponent()
        guard BoxVMEnding.end(
            configDirectory: configuration, project: settlement.project, limit: BoxVMEnding.openingLimit)
        else { return false }
        return settlement.isThere == false || BoxVMHomecoming.finish(
            configDirectory: configuration, project: settlement.project, boxRoot: settlement.copy.path)
    }

    /// For the owner, when their project or the box's work is not where they
    /// left it.
    static func notice(_ landing: ProjectCopyRecovery.Landing, _ copy: ProjectCopyRecovery.Copy) -> String? {
        var words = "rv closed a box that was cut off"
        switch landing {
        case .none, .changedSince, .failed:
            guard case .kept = copy else { return nil }
            words += "."
        case .takenBack(let earlier):
            words += " while it landed its work, and put your project back as it was before that."
            if let earlier {
                words += " You have changed some of those files since, so they stay as they are."
                    + " Their earlier versions are in \(DisplayedText.field(earlier))."
            }
        }
        if case .kept(let path) = copy { words += " The box's changes are kept in \(DisplayedText.field(path))." }
        return words
    }

    // MARK: Abandon

    /// What the copy has that the project does not. Changes nothing.
    static func abandonReport(
        _ workspace: WorkspaceReconstruction, identity: WorkspaceDurableIdentity
    ) -> WorkspaceAbandonReport? {
        guard let settlement = settlement(workspace.originalPath, identity) else { return nil }
        return WorkspaceAbandonReport(
            workspace: workspace.id, originalPath: workspace.originalPath, volumePresent: settlement.isThere,
            discarded: [], discardedCount: 0, retained: [], retainedCount: 0, uncomparedCount: 0, truncated: false)
    }

    /// Takes the box's work out of the project, but for the files someone
    /// has changed since, and keeps the copy.
    static func dropCopy(
        _ workspace: WorkspaceReconstruction,
        identity: WorkspaceDurableIdentity,
        log: URL,
        progress: inout Set<WorkspaceLifecycleRecord.Kind>,
        report: inout WorkspaceAbandonReport
    ) -> Step {
        guard let settlement = settlement(workspace.originalPath, identity) else { return .failed }
        switch settlement.takeBackLanding(leavingChanged: true) {
        case .none: break
        case .takenBack(let earlier): report.earlierVersions = earlier
        case .changedSince, .failed: return .failed
        }
        guard takeLastWork(settlement, log: log) else { return .failed }
        // Once the project has nothing more of the box's.
        let unlanded = settlement.unlanded()
        switch settlement.settleCopy(unlanded: unlanded) {
        case .gone: break
        case .kept(let path): report.retainedImage = path
        case .failed: return .failed
        }
        BoxVMEnding.isOver(configDirectory: log.deletingLastPathComponent(), project: workspace.originalPath)
        report.discardedCount = unlanded?.count ?? 0
        report.discarded = Array((unlanded ?? []).sorted().prefix(WorkspaceVolumeDiffer.listedLimit))
        report.truncated = report.discarded.count < report.discardedCount
        return mark(.originalRestored, workspace, log: log, progress: &progress) ? .done : .failed
    }
}
#endif
