#if os(Linux)
import Foundation
import Glibc
import RVDomain
import RVIsolationCore
import Synchronization

/// A workspace's private copy on Linux: a folder in rv's configuration,
/// `boxes/<project>/copy-<token>`, that only its owner can open.
///
/// The project itself never moves and stays in use, so a crash can't hide it
/// and what you change in it meanwhile is yours: `ProjectCopyPlanner` says
/// what may land. Both folders are held open, so neither can be exchanged
/// for another behind the same path.
final class ProjectCopyBoundary: WorkspaceBoundary {
    private struct Held: ~Copyable, Sendable {
        /// Nil once the box is closed.
        var project: OwnedDescriptor?
        var copy: OwnedDescriptor?
        /// `boxes/<project>`, which the copy is in.
        var folder: OwnedDescriptor?
        var baseline: [String: ProjectBaseline]
        var outcome = WorkspacePublishOutcome.notRun
        var programsLeft = false
        var keptAt: String?

        var unlanded: WorkspaceUnlanded {
            guard copy == nil else { return .hostStays }
            guard keptAt != nil else { return .leftToRecovery }
            return switch outcome {
            case .notRun, .rejected, .rolledBack: .over
            // Some of it is in the project: a recovery has to look.
            case .committed, .residual, .interrupted: .leftToRecovery
            }
        }
    }

    private struct Folder {
        let device: UInt64
        let inode: UInt64

        /// Whether `path` still names it.
        func isAt(_ path: String) -> Bool {
            var info = stat()
            return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
                && UInt64(info.st_dev) == device && UInt64(info.st_ino) == inode
        }
    }

    static let copyPrefix = "copy-"
    /// A copy whose work did not land.
    static let keptPrefix = "kept-"

    let projectPath: String
    let boxRoot: String
    /// What the copy lacks, for the owner.
    let leftOut: [ProjectLeftOut]
    private let token: String
    private let project: Folder
    private let copy: WorkspaceCopyIdentity
    private let held: Mutex<Held>

    private init(
        projectPath: String, project: Folder, token: String, copy: WorkspaceCopyIdentity,
        leftOut: [ProjectLeftOut], held: consuming Held
    ) {
        self.projectPath = projectPath
        self.project = project
        self.token = token
        self.copy = copy
        self.boxRoot = copy.path
        self.leftOut = leftOut
        self.held = Mutex(held)
    }

    // MARK: Making it

    /// Copies the project at `projectPath` (canonical) into rv's
    /// configuration. On failure nothing of the copy is left.
    static func open(
        project projectPath: String, configurationDirectory: URL
    ) -> Result<ProjectCopyBoundary, IsolationApplyError> {
        if blockingWorkIsCancelled() { return .failure(.cancelled) }
        guard var project = OwnedDescriptor(
            Glibc.open(projectPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)),
            let info = ProjectTree.info(project.raw)
        else { return .failure(.workspacePathUnresolvable) }
        guard let place = prepareFolder(project: projectPath, configurationDirectory: configurationDirectory),
            var folder = OwnedDescriptor(Glibc.open(place, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        else { return .failure(refusal(.failed("rv's own folder", errno))) }
        // rv's configuration would be copied into itself, and into the box.
        guard place.hasPrefix(projectPath + "/") == false else { return .failure(.workspacePathUnsafe) }
        let token = String(UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(12))
        let name = copyPrefix + token
        // Clear of the numbers a run's own descriptors are given.
        guard project.relocate(above: 16), folder.relocate(above: 16), mkdirat(folder.raw, name, 0o700) == 0,
            var copy = ProjectTree.openFolder(name, in: folder.raw), copy.relocate(above: 16)
        else { return .failure(refusal(.ofCall("rv's own folder"))) }
        switch fill(copy.raw, from: project.raw, path: place + "/" + name) {
        case .failure(let error):
            _ = remove(copy.raw, name, in: folder.raw)
            return .failure(refusal(error))
        case .success(let made):
            let held = Held(project: project, copy: copy, folder: folder, baseline: made.baseline)
            return .success(ProjectCopyBoundary(
                projectPath: projectPath, project: Folder(device: UInt64(info.st_dev), inode: UInt64(info.st_ino)),
                token: token, copy: made.identity, leftOut: made.leftOut, held: held))
        }
    }

    /// `boxes/<project>`, made owner-only, by its real path.
    private static func prepareFolder(project: String, configurationDirectory: URL) -> String? {
        guard let boxes = CageImagePlan.prepareFolder(configurationDirectory: configurationDirectory),
            case .path(let path) = posixRealpathRead(boxes.path),
            let id = BoxProjectIdentity.id(forCanonicalProject: project)?.rawValue,
            BoxFolder.with(id, in: path, making: .private, made: nil, { _ in true })
        else { return nil }
        return path + "/" + id
    }

    private struct Made {
        var identity: WorkspaceCopyIdentity
        var baseline: [String: ProjectBaseline]
        var leftOut: [ProjectLeftOut]
    }

    private static func fill(_ copy: Int32, from project: Int32, path: String) -> Result<Made, ProjectTreeError> {
        ProjectCopying.copy(project: project, to: copy).flatMap { copied in
            guard let info = ProjectTree.info(copy) else { return .failure(.failed(".", errno)) }
            let created = PlatformPath.created(path)
            return .success(Made(
                identity: WorkspaceCopyIdentity(
                    path: path, device: UInt64(info.st_dev), inode: UInt64(info.st_ino),
                    createdSeconds: created?.seconds, createdNanoseconds: created?.nanoseconds),
                baseline: copied.baseline, leftOut: copied.leftOut))
        }
    }

    private static func refusal(_ error: ProjectTreeError) -> IsolationApplyError {
        let why: String
        switch error {
        case .cancelled:
            return .cancelled
        case .diskFull:
            why = "it would leave less than 512 MB free on the disk that holds rv's folder"
        case .tooDeep(let name):
            why = "the folders in \(BoxVMHomecoming.Failure.shown(name)) are nested too deep"
        case .failed(let name, let reason):
            why = "\(name == "." || name.isEmpty ? "the project folder" : BoxVMHomecoming.Failure.shown(name)): "
                + String(cString: strerror(reason))
        }
        return .resourceStagingFailed("a private copy of the project: " + why)
    }

    // MARK: What it is

    var volumeDeviceIdentifier: UInt64 { copy.device }
    var diskIdentifier: String { "" }
    var isReleased: Bool { held.withLock { $0.copy == nil } }
    var publishOutcome: WorkspacePublishOutcome { held.withLock { $0.outcome } }
    var retainedRejectedImagePath: String? { held.withLock { $0.keptAt } }

    var unlanded: WorkspaceUnlanded { held.withLock { $0.unlanded } }

    /// What the project and the copy held when the box opened.
    var baseline: [String: ProjectBaseline] { held.withLock { $0.baseline } }

    func remainsEstablished() -> Bool {
        isReleased == false && Folder(device: copy.device, inode: copy.inode).isAt(boxRoot)
    }

    func isWorkspaceFolder(device: UInt64, inode: UInt64) -> Bool {
        device == project.device && inode == project.inode
    }

    var openingNotice: String? {
        guard let first = leftOut.first else { return nil }
        let name = BoxVMHomecoming.Failure.shown(first.relative)
        let others = leftOut.count - 1
        return others == 0
            ? "rv left \(name) out of the box: \(first.reason.words). The project keeps it."
            : "rv left \(name) out of the box: \(first.reason.words). It left out \(others) more. The project keeps them."
    }

    func heldDescriptors() -> [Int32] {
        held.withLock { [$0.project?.raw, $0.copy?.raw, $0.folder?.raw] }.compactMap(\.self)
    }

    func savedFileData(_ relative: String) -> Data? {
        isReleased ? nil : BoxCopySecretMask.read(relative, in: projectPath, limit: 64 << 20)
    }

    /// Masks the copy, then takes what rv wrote for what the box started
    /// with: a masked file the box leaves alone is one it did not change.
    func maskSecrets(
        mint: BoxCopySecretMask.Mint
    ) -> Result<BoxCopySecretMask.Manifest, BoxCopySecretMask.Refusal> {
        BoxCopySecretMask.maskTree(root: URL(fileURLWithPath: boxRoot), mint: mint).flatMap { manifest in
            for file in Set(manifest.swaps.map(\.file)) {
                guard let now = copyStamp(file), held.withLock({ $0.baseline[file]?.copy = now }) != nil else {
                    return .failure(.notWritten(file))
                }
            }
            return .success(manifest)
        }
    }

    private func copyStamp(_ relative: String) -> ProjectFileStamp? {
        var info = stat()
        return lstat(boxRoot + "/" + relative, &info) == 0 ? ProjectFileStamp(info) : nil
    }

    func writeSnapshot(to url: URL) -> Result<(device: UInt64, inode: UInt64), IsolationApplyError> {
        ProjectCopySnapshot(baseline).write(to: url)
    }

    func recoveryIdentity(
        lockPath: String, lockDevice: UInt64, lockInode: UInt64, ownerToken: UUID,
        snapshotPath: String, snapshotDevice: UInt64, snapshotInode: UInt64
    ) -> WorkspaceDurableIdentity {
        WorkspaceDurableIdentity(
            savedPath: projectPath, savedDevice: project.device, savedInode: project.inode,
            quarantinePath: "", volumeDevice: copy.device, disk: "", mountSource: "",
            lockPath: lockPath, lockDevice: lockDevice, lockInode: lockInode, ownerToken: ownerToken,
            snapshotPath: snapshotPath, snapshotDevice: snapshotDevice, snapshotInode: snapshotInode, copy: copy)
    }

    func wasRecorded() {}

    // MARK: Closing it

    func publishAndRestore() -> Result<Void, IsolationApplyError> {
        guard let open = lend() else {
            if case .committed = publishOutcome { return .success(()) }
            return .failure(.workspaceInodeBoundaryFailed)
        }
        // Someone moved the copy, so rv can't say where its work is. Nothing
        // lands, and nothing is removed, there or at its old path.
        guard remainsEstablished() else {
            release()
            return .failure(.workspaceInodeBoundaryFailed)
        }
        let outcome = publish(ProjectCopyLook(
            project: LiveProject(folder: open.project.raw, device: project.device), box: open.copy.raw))
        held.withLock { $0.outcome = outcome }
        if case .committed = outcome {
            // The work is home; a copy that will not go is only in the way.
            _ = removeCopy()
            return .success(())
        }
        keepCopy()
        return .failure(.workspaceInodeBoundaryFailed)
    }

    func programsMayBeLeft() { held.withLock { $0.programsLeft = true } }

    private func publish(_ look: ProjectCopyLook) -> WorkspacePublishOutcome {
        guard held.withLock({ $0.programsLeft }) == false else {
            return .rejected([WorkspacePublishRejection(relative: "the box's copy", reason: .programsLeft)])
        }
        guard project.isAt(projectPath) else {
            return .rejected([WorkspacePublishRejection(relative: projectPath, reason: .projectMoved)])
        }
        let baseline = baseline
        // Masked keys get their real values back first, so a placeholder
        // never lands on one of yours.
        guard BoxCopySecretMask.unmaskTree(
            boxRoot: boxRoot, savedRoot: projectPath,
            leaving: { file in baseline[file].map { $0.copy == copyStamp(file) } ?? false })
        else { return .notRun }
        return ProjectCopyPublish(look: look, baseline: baseline, rollback: ProjectTree.rollbackPrefix + token).run()
    }

    func discardAndRestore() -> Result<Void, IsolationApplyError> {
        removeCopy() ? .success(()) : .failure(.workspaceInodeBoundaryFailed)
    }

    private struct Loan: ~Copyable {
        let project: OwnedDescriptor
        let copy: OwnedDescriptor
        let folder: OwnedDescriptor

        init?(project: Int32?, copy: Int32?, folder: Int32?) {
            guard let project, let copy, let folder, let project = OwnedDescriptor(duplicating: project),
                let copy = OwnedDescriptor(duplicating: copy), let folder = OwnedDescriptor(duplicating: folder)
            else { return nil }
            self.project = project
            self.copy = copy
            self.folder = folder
        }
    }

    /// The open folders, for this caller alone: a close on another thread
    /// can't give their numbers to something else meanwhile. Nil once closed.
    private func lend() -> Loan? {
        held.withLock { Loan(project: $0.project?.raw, copy: $0.copy?.raw, folder: $0.folder?.raw) }
    }

    private func release(keptAt path: String? = nil) {
        held.withLock { held in
            held.project = nil
            held.copy = nil
            held.folder = nil
            held.keptAt = path
        }
    }

    /// True also when it went earlier.
    private func removeCopy() -> Bool {
        guard let open = lend() else { return isReleased }
        guard Self.remove(open.copy.raw, Self.copyPrefix + token, in: open.folder.raw) else { return false }
        release()
        return true
    }

    /// Its name then says that it waits for its owner.
    private func keepCopy() {
        guard let open = lend() else { return }
        let (name, kept) = (Self.copyPrefix + token, Self.keptPrefix + token)
        let renamed = renameToNewName(name, in: open.folder.raw, to: kept, under: open.folder.raw) == 0
        release(keptAt: boxRoot.dropLast(name.count) + (renamed ? kept : name))
    }

    /// Removes what the held folder has in it, and its name only while that
    /// is still the folder rv made.
    private static func remove(_ copy: Int32, _ name: String, in folder: Int32) -> Bool {
        guard ProjectTree.removeContents(of: copy) else { return false }
        guard let made = ProjectTree.info(copy), let named = ProjectTree.info(name, in: folder),
            made.st_ino == named.st_ino, made.st_dev == named.st_dev
        else { return true }
        return unlinkat(folder, name, AT_REMOVEDIR) == 0
    }
}

extension ProjectLeftOut.Reason {
    /// For the owner.
    var words: String {
        switch self {
        case .special: "it is a socket, pipe or device"
        case .otherFileSystem: "it is on another disk"
        case .unreadable: "rv may not read it"
        case .name: "its name is not plain text"
        }
    }
}
#endif
