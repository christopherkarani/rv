#if os(Linux)
import CRVLinux
import Foundation
import Glibc
import RVDomain
import RVIsolationCore

/// Lands a box's work in the project (Linux).
///
/// The new versions are written first, in a folder of rv's own inside the
/// project (so on its file system), and flushed to disk. Then each takes its
/// place in one step, and what it replaced moves into that folder: no file is
/// ever half written, and a file's other names keep the old content. When
/// one step fails, everything done goes back.
struct ProjectCopyPublish {
    let look: ProjectCopyLook
    let baseline: [String: ProjectBaseline]
    /// `.rv-rollback-<token>`.
    let rollback: String
    /// Whether to swap names where the file system can; a test says no.
    var swaps = true

    func run() -> WorkspacePublishOutcome {
        let tree: ProjectCopyTree
        switch ProjectTree.read(look.box) {
        case .failure(.cancelled), .failure(.diskFull): return .notRun
        case .failure(.tooDeep(let name)), .failure(.failed(let name, _)):
            return .rejected([WorkspacePublishRejection(relative: name, reason: .unreadable)])
        case .success(let read):
            guard read.leftOut.isEmpty else { return .rejected(read.leftOut.map(Self.refusal)) }
            tree = read.tree
        }
        switch ProjectCopyPlanner.plan(baseline: baseline, box: tree, facts: look.facts) {
        case .stopped: return .notRun
        case .refused(let refusals): return .rejected(refusals)
        case .steps(let plan): return plan.steps.isEmpty ? .committed(leftovers: []) : carryOut(plan)
        }
    }

    private static func refusal(_ left: ProjectLeftOut) -> WorkspacePublishRejection {
        WorkspacePublishRejection(
            relative: left.relative, reason: left.reason == .special ? .unsupportedFileType : .unreadable)
    }

    private func carryOut(_ plan: ProjectCopyPlan) -> WorkspacePublishOutcome {
        guard let folder = ProjectRollback.make(rollback, in: look.project.folder),
            var commit = ProjectCopyCommit(look: look, removed: plan.removed, rollback: folder, swaps: swaps)
        else { return .rejected([WorkspacePublishRejection(relative: rollback, reason: .unreadable)]) }
        // All of it on disk, and the record of it, before anything moves.
        var failure = commit.stage(plan.steps)
        WorkspacePublishFaults.reached?(.staged)
        if failure == nil, folder.write(commit.record) == false { failure = rollback }
        if let failure {
            _ = folder.remove()
            return .rolledBack(failedAt: failure)
        }
        WorkspacePublishFaults.reached?(.recorded)
        guard let failedAt = commit.apply(plan.steps) else {
            WorkspacePublishFaults.reached?(.stepped)
            _ = rv_linux_sync(look.project.folder)
            return .committed(leftovers: folder.remove() ? [] : [rollback])
        }
        guard let undo = ProjectLandingUndo(
            project: look.project, record: commit.record, rollback: folder, swaps: swaps)
        else {
            return .residual(failedAt: failedAt, unrestored: ["everything it had changed (rv kept it in \(rollback))"])
        }
        let left = undo.run()
        guard left.isEmpty else {
            return .residual(failedAt: failedAt, unrestored: folder.close(keeping: left).map { one in
                one.kept.map { "\(one.relative) (rv kept it in \(rollback)/\($0))" } ?? one.relative
            })
        }
        _ = folder.remove()
        return .rolledBack(failedAt: failedAt)
    }
}

/// The steps of one publish. `ProjectLandingUndo` is the way back.
private struct ProjectCopyCommit: ~Copyable {
    private let look: ProjectCopyLook
    private let removed: [String: ProjectFileStamp]
    private let new: OwnedDescriptor
    private let old: OwnedDescriptor
    private let folders: OwnedDescriptor
    /// Whether the file system swaps two names in one step. One that can't
    /// gets the old file moved out and the new one in.
    private let swaps: Bool
    /// What `apply` is about to do, made by `stage`.
    private(set) var record = ProjectLandingRecord()
    /// The folders that wait under `folders/`, by the name each will have.
    private var waiting: [String: String] = [:]

    init?(
        look: ProjectCopyLook, removed: [String: ProjectFileStamp], rollback: borrowing ProjectRollback,
        swaps wanted: Bool
    ) {
        guard let new = rollback.part(ProjectRollback.new), let old = rollback.part(ProjectRollback.old),
            let folders = rollback.part(ProjectRollback.folders)
        else { return nil }
        self.look = look
        self.removed = removed
        self.new = new
        self.old = old
        self.folders = folders
        let (one, other) = (ProjectRollback.new, ProjectRollback.old)
        swaps = wanted && rv_linux_rename_swap(rollback.folder.raw, one, rollback.folder.raw, other) == 0
            && rv_linux_rename_swap(rollback.folder.raw, one, rollback.folder.raw, other) == 0
    }

    // MARK: Before anything in the project changes

    /// Writes every new version where its step takes it from, and the record
    /// of the steps. The name of the first that failed.
    mutating func stage(_ steps: [ProjectCopyPlan.Step]) -> String? {
        var content = FileContentCopy(spare: ProjectCopying.spare)
        for step in steps {
            guard let staged = stage(step, &content) else { return step.relative }
            record.steps.append(staged)
        }
        return nil
    }

    private mutating func stage(
        _ step: ProjectCopyPlan.Step, _ content: inout FileContentCopy
    ) -> ProjectLandingRecord.Step? {
        switch step {
        case .makeFolder(let relative):
            stageFolder(relative)
        case .addFile(let relative, let mode):
            stageFile(relative, in: new.raw, mode: mode, over: false, content: &content)
                ? Self.stamp(relative, in: new.raw).map { .add(relative, ours: $0) } : nil
        case .addLink(let relative, let target):
            stageLink(relative, in: new.raw, target: target)
                ? Self.stamp(relative, in: new.raw).map { .add(relative, ours: $0) } : nil
        case .replaceFile(let relative, let mode, _):
            stageFile(relative, in: replacements, mode: mode, over: true, content: &content)
                ? Self.stamp(relative, in: replacements).map { .replace(relative, ours: $0) } : nil
        case .replaceLink(let relative, let target, _):
            stageLink(relative, in: replacements, target: target)
                ? Self.stamp(relative, in: replacements).map { .replace(relative, ours: $0) } : nil
        case .remove(let relative, _), .removeFolder(let relative, _):
            .take(relative)
        case .setMode(let relative, let mode, let file):
            .setMode(relative, from: file.mode, to: mode, of: file.inode)
        case .setFolderMode(let relative, let mode):
            folderMode(relative).map { .setMode(relative, from: $0.mode, to: mode, of: $0.inode) }
        }
    }

    private static func stamp(_ relative: String, in folder: Int32) -> ProjectFileStamp? {
        ProjectTree.place(relative, under: folder)?.stamp
    }

    /// Made here and moved into the project later, so its inode is on record.
    private mutating func stageFolder(_ relative: String) -> ProjectLandingRecord.Step? {
        let name = String(waiting.count)
        guard mkdirat(folders.raw, name, 0o700) == 0 else { return nil }
        waiting[relative] = name
        if let owner = newOwner { _ = fchownat(folders.raw, name, owner.uid, owner.gid, AT_SYMLINK_NOFOLLOW) }
        return ProjectTree.info(name, in: folders.raw).map { .makeFolder(relative, ours: UInt64($0.st_ino)) }
    }

    /// Of a folder of the project, or of one that will be.
    private func folderMode(_ relative: String) -> (mode: UInt32, inode: UInt64)? {
        let info = waiting[relative].map { ProjectTree.info($0, in: folders.raw) } ?? look.project.place(relative)?.info
        guard let info, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        return (info.st_mode & 0o777, UInt64(info.st_ino))
    }

    /// Where a replacement waits: a swap leaves the old file in its place.
    private var replacements: Int32 { swaps ? old.raw : new.raw }

    private func stageLink(_ relative: String, in folder: Int32, target: String) -> Bool {
        guard let place = ProjectTree.place(relative, under: folder, making: true), symlinkat(target, place.folder.raw, place.name) == 0
        else { return false }
        if let owner = newOwner { _ = fchownat(place.folder.raw, place.name, owner.uid, owner.gid, AT_SYMLINK_NOFOLLOW) }
        return true
    }

    private func stageFile(
        _ relative: String, in folder: Int32, mode: UInt32, over: Bool, content: inout FileContentCopy
    ) -> Bool {
        guard let place = ProjectTree.place(relative, under: folder, making: true), let source = ProjectTree.place(relative, under: look.box),
            let from = ProjectTree.openFile(source.name, in: source.folder.raw), let info = ProjectTree.info(from.raw),
            let to = OwnedDescriptor(openat(
                place.folder.raw, place.name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600))
        else { return false }
        do throws(ProjectTreeError) {
            try content.copy(from: from.raw, to: to.raw, size: info.st_size, name: relative)
        } catch {
            return false
        }
        if over {
            guard keepOwnerAndAttributes(relative, on: to.raw) else { return false }
        } else if let owner = newOwner {
            _ = fchown(to.raw, owner.uid, owner.gid)
        }
        guard fchmod(to.raw, mode) == 0 else { return false }
        return to.close()
    }

    /// The new version belongs to whom the old one did, where rv may say so,
    /// and has its `user.` attributes: no box brings any home.
    private func keepOwnerAndAttributes(_ relative: String, on file: Int32) -> Bool {
        guard let place = look.project.place(relative), let live = ProjectTree.openFile(place.name, in: place.folder.raw),
            let info = ProjectTree.info(live.raw), let names = listXattrNames(live.raw)
        else { return false }
        _ = fchown(file, info.st_uid, info.st_gid)
        return names.filter { $0.hasPrefix("user.") }.allSatisfy { name in
            readXattr(live.raw, name).map { writeXattr(file, name, $0) } ?? false
        }
    }

    /// What root adds to a project belongs to the project's owner.
    private var newOwner: (uid: uid_t, gid: gid_t)? {
        guard geteuid() == 0, let info = ProjectTree.info(look.project.folder) else { return nil }
        return (info.st_uid, info.st_gid)
    }

    // MARK: The project

    /// The name of the first step that failed.
    func apply(_ steps: [ProjectCopyPlan.Step]) -> String? {
        for (index, step) in steps.enumerated() {
            if let fault = WorkspacePublishFaults.commitFault, fault(index, step.relative) { return step.relative }
            if apply(step) == false { return step.relative }
        }
        return nil
    }

    private func apply(_ step: ProjectCopyPlan.Step) -> Bool {
        switch step {
        case .makeFolder(let relative): makeFolder(relative)
        case .addFile(let relative, _), .addLink(let relative, _): add(relative)
        case .replaceFile(let relative, _, let over), .replaceLink(let relative, _, let over):
            swaps ? swap(relative, over: over) : exchange(relative, over: over)
        case .setMode(let relative, let mode, let file): setMode(relative, mode, of: file)
        case .remove(let relative, let file): take(relative, expecting: file)
        case .removeFolder(let relative, let folder): takeFolder(relative, expecting: folder)
        case .setFolderMode(let relative, let mode): setFolderMode(relative, mode)
        }
    }

    private func makeFolder(_ relative: String) -> Bool {
        guard let name = waiting[relative], let folder = ProjectTree.openFolder(".", in: folders.raw),
            let to = look.project.place(relative)
        else { return false }
        return ProjectTree.move(ProjectTree.Place(folder: folder, name: name), to: to)
    }

    private func add(_ relative: String) -> Bool {
        guard let from = ProjectTree.place(relative, under: new.raw), let to = look.project.place(relative) else {
            return false
        }
        return ProjectTree.move(from, to: to)
    }

    /// Swaps the new version in, and looks at what came out: someone may have
    /// written in it, or put another file there, since rv compared it.
    private func swap(_ relative: String, over: ProjectFileStamp) -> Bool {
        guard let mine = ProjectTree.place(relative, under: old.raw), let theirs = look.project.place(relative),
            rv_linux_rename_swap(mine.folder.raw, mine.name, theirs.folder.raw, theirs.name) == 0
        else { return false }
        return mine.stamp?.holdsContent(of: over) == true
    }

    /// The same in two steps, where the file system has no swap.
    private func exchange(_ relative: String, over: ProjectFileStamp) -> Bool {
        guard take(relative, expecting: over) else { return false }
        WorkspacePublishFaults.reached?(.taken(relative))
        return add(relative)
    }

    /// Moves what is under the name out of the project, to where it can come
    /// back from.
    private func take(_ relative: String) -> ProjectTree.Place? {
        guard let from = look.project.place(relative),
            let to = ProjectTree.place(relative, under: old.raw, making: true), ProjectTree.move(from, to: to)
        else { return nil }
        return to
    }

    private func take(_ relative: String, expecting: ProjectFileStamp) -> Bool {
        take(relative)?.stamp?.holdsContent(of: expecting) == true
    }

    private func takeFolder(_ relative: String, expecting: ProjectFileStamp) -> Bool {
        guard let to = take(relative), let info = to.info, UInt64(info.st_ino) == expecting.inode,
            let folder = ProjectTree.openFolder(to.name, in: to.folder.raw)
        else { return false }
        return holdsOnlyRemoved(folder.raw, relative)
    }

    /// Whether nothing came into the folder since rv listed it.
    private func holdsOnlyRemoved(_ folder: Int32, _ relative: String) -> Bool {
        guard case .success(let listing) = ProjectTree.list(folder, device: look.project.device, isRoot: false),
            listing.isOtherCheckout == false, listing.leftOut.isEmpty
        else { return false }
        return listing.entries.allSatisfy { entry in
            let child = relative + "/" + entry.name
            guard let expected = removed[child] else { return false }
            guard entry.stamp.kind == .folder else { return entry.stamp.holdsContent(of: expected) }
            guard let open = ProjectTree.openFolder(entry.name, in: folder) else { return false }
            return holdsOnlyRemoved(open.raw, child)
        }
    }

    private func setMode(_ relative: String, _ mode: UInt32, of file: ProjectFileStamp) -> Bool {
        guard let place = look.project.place(relative), place.stamp?.holdsContent(of: file) == true else {
            return false
        }
        return ProjectTree.setMode(place, mode)
    }

    private func setFolderMode(_ relative: String, _ mode: UInt32) -> Bool {
        guard let place = look.project.place(relative), let info = place.info, info.st_mode & S_IFMT == S_IFDIR else {
            return false
        }
        return ProjectTree.setMode(place, mode)
    }
}
#endif
