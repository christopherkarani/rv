#if os(Linux)
import CRVLinux
import Foundation
import Glibc
import RVIsolationCore

/// `<project>/.rv-rollback-<token>`, where a landing keeps what it needs to
/// take itself back: the new versions until they go in (`new/`, `folders/`),
/// what they replaced (`old/`), and the record of both.
///
/// It is in the project because a name moves in one step only within one file
/// system. rv never copies, lands or lists it.
struct ProjectRollback: ~Copyable {
    enum Recorded: Equatable {
        /// No step was taken, or every one was.
        case none
        case landing(ProjectLandingRecord)
        /// rv can't say what the landing did.
        case damaged
    }

    static let new = "new"
    static let old = "old"
    static let folders = "folders"
    /// What a landing took from you and could not give back.
    static let kept = "kept"

    let name: String
    let project: Int32
    let folder: OwnedDescriptor

    /// Makes an empty one. Nil, with nothing made, when the name is taken.
    static func make(_ name: String, in project: Int32) -> ProjectRollback? {
        guard mkdirat(project, name, 0o700) == 0 else { return nil }
        guard let made = open(name, in: project) else {
            unlinkat(project, name, AT_REMOVEDIR)
            return nil
        }
        for part in [new, old, folders] where mkdirat(made.folder.raw, part, 0o700) != 0 {
            _ = made.remove()
            return nil
        }
        return made
    }

    static func open(_ name: String, in project: Int32) -> ProjectRollback? {
        guard let folder = ProjectTree.openFolder(name, in: project) else { return nil }
        return ProjectRollback(name: name, project: project, folder: folder)
    }

    func part(_ name: String) -> OwnedDescriptor? { ProjectTree.openFolder(name, in: folder.raw) }

    // MARK: The record

    /// On disk, with everything written before it, once this is true.
    func write(_ record: ProjectLandingRecord) -> Bool {
        let part = ProjectLandingRecord.fileName + ".part"
        guard let data = record.data,
            let file = OwnedDescriptor(openat(
                folder.raw, part, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)),
            writeAll(file.raw, data), fsync(file.raw) == 0, file.close(),
            renameat(folder.raw, part, folder.raw, ProjectLandingRecord.fileName) == 0
        else { return false }
        return rv_linux_sync(project) == 0
    }

    func recorded() -> Recorded {
        guard let file = ProjectTree.openFile(ProjectLandingRecord.fileName, in: folder.raw) else {
            return errno == ENOENT ? .none : .damaged
        }
        guard let info = ProjectTree.info(file.raw), info.st_mode & S_IFMT == S_IFREG,
            let data = BoxFileRead.contents(descriptor: file.raw, limit: 256 << 20), let record = ProjectLandingRecord(data)
        else { return .damaged }
        return .landing(record)
    }

    // MARK: The end of it

    /// Removes the folder. The record goes first and for good: from then on
    /// what is left here is of no use, whatever stops rv meanwhile.
    func remove() -> Bool {
        forgetRecord() && ProjectTree.removeContents(of: folder.raw) && removeFolder()
    }

    /// Whether it holds versions that could not go back.
    var keepsSome: Bool { part(Self.kept) != nil }

    /// Removes all but what `left` says could not go back. That moves to
    /// `kept/` first, while the record still says what it is. Each name's
    /// new place.
    func close(keeping left: [ProjectLandingUndo.Left]) -> [ProjectLandingUndo.Left] {
        var moved: [ProjectLandingUndo.Left] = []
        for one in left {
            guard let from = one.kept else {
                moved.append(one)
                continue
            }
            let to = Self.kept + "/" + one.relative
            guard let old = ProjectTree.place(from, under: folder.raw),
                let place = ProjectTree.place(to, under: folder.raw, making: true), ProjectTree.move(old, to: place)
            else { return moved + left.dropFirst(moved.count) }
            moved.append(ProjectLandingUndo.Left(relative: one.relative, kept: to))
        }
        guard rv_linux_sync(project) == 0, forgetRecord() else { return moved }
        for part in [Self.new, Self.old, Self.folders] {
            if let open = self.part(part), ProjectTree.removeContents(of: open.raw) {
                unlinkat(folder.raw, part, AT_REMOVEDIR)
            }
        }
        if keepsSome == false { _ = removeFolder() }
        return moved
    }

    private func forgetRecord() -> Bool {
        guard unlinkat(folder.raw, ProjectLandingRecord.fileName, 0) == 0 || errno == ENOENT,
            fsync(folder.raw) == 0
        else { return false }
        WorkspacePublishFaults.reached?(.forgotten)
        return true
    }

    private func removeFolder() -> Bool { unlinkat(project, name, AT_REMOVEDIR) == 0 }

    private func writeAll(_ file: Int32, _ data: Data) -> Bool {
        var rest = [UInt8](data)
        while rest.isEmpty == false {
            let count = Glibc.write(file, rest, rest.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return false }
            rest.removeFirst(count)
        }
        return true
    }
}
#endif
