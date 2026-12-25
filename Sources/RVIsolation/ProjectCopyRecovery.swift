#if os(Linux)
import CRVLinux
import Foundation
import Glibc
import RVDomain
import RVIsolationCore

/// What a box leaves behind when its host dies (Linux), and what becomes of
/// it. The project never moved, so two things are left to settle:
///
/// - A landing that was cut short is taken back. The project is then as it
///   was before it.
/// - The box's copy goes when the project has everything in it. Otherwise it
///   stays, as `kept-<token>`, for its owner. rv never lands it by itself:
///   nobody has looked at it.
///
/// Each step can stop anywhere and be done again.
struct ProjectCopyRecovery {
    /// How a landing that was cut short was settled.
    enum Landing: Equatable {
        /// There was none.
        case none
        /// `earlier` is the folder with the versions rv could not put back,
        /// because someone has changed the files since.
        case takenBack(earlier: String?)
        /// Someone changed what it had landed. Nothing was done.
        case changedSince
        case failed
    }

    enum Copy: Equatable {
        case gone
        case kept(String)
        case failed
    }

    let project: String
    let copy: WorkspaceCopyIdentity
    let snapshotPath: String
    let snapshotInode: UInt64

    private var place: (folder: String, token: String)? {
        guard let slash = copy.path.lastIndex(of: "/") else { return nil }
        let name = copy.path[copy.path.index(after: slash)...]
        guard name.hasPrefix(ProjectCopyBoundary.copyPrefix) else { return nil }
        return (String(copy.path[..<slash]), String(name.dropFirst(ProjectCopyBoundary.copyPrefix.count)))
    }

    /// Whether the path is one rv gives a copy of this project.
    var isOurs: Bool {
        guard let place, let id = BoxProjectIdentity.id(forCanonicalProject: project)?.rawValue else { return false }
        return place.folder.hasSuffix("/" + id) && place.token.isEmpty == false
            && place.token.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) }
    }

    /// Whether the box's copy is still where it was made.
    var isThere: Bool { open(ProjectCopyBoundary.copyPrefix) != nil }

    func openProject() -> OwnedDescriptor? {
        OwnedDescriptor(Glibc.open(project, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
    }

    // MARK: The landing

    /// `leavingChanged` takes back what it can around the names someone has
    /// changed since. Without it any such name stops this before it begins.
    func takeBackLanding(leavingChanged: Bool) -> Landing {
        guard let place, let folder = openProject(), let info = ProjectTree.info(folder.raw) else {
            // Another thing is there now, so not what a landing changed.
            return [ENOENT, ENOTDIR, ELOOP].contains(errno) ? .none : .failed
        }
        let name = ProjectTree.rollbackPrefix + place.token
        guard let rollback = ProjectRollback.open(name, in: folder.raw) else {
            return errno == ENOENT ? .none : .failed
        }
        let live = LiveProject(folder: folder.raw, device: UInt64(info.st_dev))
        switch rollback.recorded() {
        case .none:
            // Taken back already, all but what someone had changed.
            guard rollback.keepsSome == false else {
                _ = rollback.close(keeping: [])
                return .takenBack(earlier: project + "/" + name)
            }
            return rollback.remove() ? .none : .failed
        case .damaged:
            return leavingChanged ? .takenBack(earlier: project + "/" + name) : .changedSince
        case .landing(let record):
            guard let undo = ProjectLandingUndo(project: live, record: record, rollback: rollback) else {
                return leavingChanged ? .takenBack(earlier: project + "/" + name) : .changedSince
            }
            if leavingChanged == false, undo.changed().isEmpty == false { return .changedSince }
            let left = undo.run()
            // Changed in the moment since, or a disk that fails.
            guard left.isEmpty || leavingChanged else { return .changedSince }
            _ = rollback.close(keeping: left)
            return .takenBack(earlier: rollback.keepsSome ? project + "/" + name : nil)
        }
    }

    // MARK: The copy

    /// What the copy has that the project does not, by name.
    func unlanded() -> [String]? {
        guard let copy = open(ProjectCopyBoundary.copyPrefix), let folder = openProject(),
            let live = ProjectTree.info(folder.raw), let made = ProjectTree.info(copy.raw),
            let baseline = baseline(project: UInt64(live.st_dev), copy: UInt64(made.st_dev)),
            case .success(let read) = ProjectTree.read(copy.raw), read.leftOut.isEmpty
        else { return nil }
        let look = ProjectCopyLook(
            project: LiveProject(folder: folder.raw, device: UInt64(live.st_dev)), box: copy.raw)
        switch ProjectCopyPlanner.plan(baseline: baseline, box: read.tree, facts: look.facts) {
        case .steps(let plan): return plan.steps.map(\.relative)
        case .refused(let refusals): return refusals.map(\.relative)
        case .stopped: return nil
        }
    }

    /// `unlanded` is what `unlanded()` said. Nil keeps the copy too: rv
    /// can't tell what is in it.
    func settleCopy(unlanded: [String]?) -> Copy {
        guard let place else { return .failed }
        guard let copy = open(ProjectCopyBoundary.copyPrefix) else {
            // Kept by an earlier try, or its owner removed it.
            return open(ProjectCopyBoundary.keptPrefix) == nil ? .gone : .kept(path(ProjectCopyBoundary.keptPrefix))
        }
        guard let folder = OwnedDescriptor(Glibc.open(place.folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        else { return .failed }
        let name = ProjectCopyBoundary.copyPrefix + place.token
        if unlanded?.isEmpty == true {
            return ProjectTree.removeContents(of: copy.raw) && unlinkat(folder.raw, name, AT_REMOVEDIR) == 0
                ? .gone : .failed
        }
        let kept = ProjectCopyBoundary.keptPrefix + place.token
        guard renameToNewName(name, in: folder.raw, to: kept, under: folder.raw) == 0 else { return .failed }
        return .kept(path(ProjectCopyBoundary.keptPrefix))
    }

    private func path(_ prefix: String) -> String { place.map { $0.folder + "/" + prefix + $0.token } ?? copy.path }

    /// The copy under one of its two names. Nil when the folder there is not
    /// the one rv made.
    func open(_ prefix: String) -> OwnedDescriptor? {
        let path = path(prefix)
        guard let open = OwnedDescriptor(Glibc.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)),
            let info = ProjectTree.info(open.raw), UInt64(info.st_ino) == copy.inode
        else { return nil }
        if let seconds = copy.createdSeconds {
            guard let born = PlatformPath.created(path), born.seconds == seconds,
                born.nanoseconds == copy.createdNanoseconds
            else { return nil }
        }
        return open
    }

    /// What both trees held when the box opened, with the numbers their
    /// disks have now.
    func baseline(project: UInt64, copy: UInt64) -> [String: ProjectBaseline]? {
        guard let file = OwnedDescriptor(Glibc.open(snapshotPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)),
            let info = ProjectTree.info(file.raw), info.st_mode & S_IFMT == S_IFREG,
            UInt64(info.st_ino) == snapshotInode,
            let data = try? Data(contentsOf: URL(fileURLWithPath: snapshotPath)),
            let snapshot = try? JSONDecoder().decode(ProjectCopySnapshot.self, from: data)
        else { return nil }
        return snapshot.baseline?.mapValues {
            ProjectBaseline(
                project: $0.project.onDevice(project), copy: $0.copy.onDevice(copy), staged: $0.staged)
        }
    }
}
#endif
