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
        // One from an earlier pass over the same copy that was cut short:
        // what it took out is what this pass takes out again.
        guard removeRollback(), mkdirat(look.project, rollback, 0o700) == 0,
            let folder = ProjectTree.openFolder(rollback, in: look.project),
            var commit = ProjectCopyCommit(look: look, removed: plan.removed, rollback: folder.raw, swaps: swaps)
        else {
            _ = removeRollback()
            return .rejected([WorkspacePublishRejection(relative: rollback, reason: .unreadable)])
        }
        var failedAt = commit.stage(plan.steps)
        // On disk before anything moves: the copy goes when this is done.
        if failedAt == nil, rv_linux_sync(look.project) != 0 { failedAt = rollback }
        if failedAt == nil { failedAt = commit.apply(plan.steps) }
        guard let failedAt else {
            _ = rv_linux_sync(look.project)
            return .committed(leftovers: removeRollback() ? [] : [rollback])
        }
        let unrestored = commit.undo()
        guard unrestored.isEmpty else {
            return .residual(
                failedAt: failedAt, unrestored: unrestored.map { "\($0.name) (rv kept it in \(rollback)/\($0.kept))" })
        }
        _ = removeRollback()
        return .rolledBack(failedAt: failedAt)
    }

    private func removeRollback() -> Bool {
        guard let folder = ProjectTree.openFolder(rollback, in: look.project) else { return errno == ENOENT }
        return ProjectTree.removeContents(of: folder.raw)
            && unlinkat(look.project, rollback, AT_REMOVEDIR) == 0
    }
}

/// The steps of one publish, and the way back from each.
private struct ProjectCopyCommit: ~Copyable {
    private enum Undo {
        /// Ours is under the name; what it replaced is at `old/<name>`.
        case swapBack(String, ours: UInt64)
        /// Ours is under a name that had nothing.
        case takeAway(String, ours: UInt64)
        /// What was under the name is at `old/<name>`.
        case putBack(String)
        case removeFolder(String)
        case setMode(String, UInt32, of: UInt64)
    }

    private let look: ProjectCopyLook
    private let removed: [String: ProjectFileStamp]
    private let new: OwnedDescriptor
    private let old: OwnedDescriptor
    /// Whether the file system swaps two names in one step. One that can't
    /// gets the old file moved out and the new one in.
    private let swaps: Bool
    private var undos: [Undo] = []

    init?(look: ProjectCopyLook, removed: [String: ProjectFileStamp], rollback: Int32, swaps wanted: Bool) {
        guard mkdirat(rollback, "new", 0o700) == 0, mkdirat(rollback, "old", 0o700) == 0,
            let new = ProjectTree.openFolder("new", in: rollback), let old = ProjectTree.openFolder("old", in: rollback)
        else { return nil }
        self.look = look
        self.removed = removed
        self.new = new
        self.old = old
        swaps = wanted && rv_linux_rename_swap(rollback, "new", rollback, "old") == 0
            && rv_linux_rename_swap(rollback, "new", rollback, "old") == 0
    }

    // MARK: Before anything in the project changes

    /// Writes every new version where its step takes it from. The name of
    /// the first that failed.
    func stage(_ steps: [ProjectCopyPlan.Step]) -> String? {
        var content = FileContentCopy(spare: ProjectCopying.spare)
        for step in steps {
            let done = switch step {
            case .addFile(let relative, let mode):
                stageFile(relative, in: new.raw, mode: mode, over: false, content: &content)
            case .replaceFile(let relative, let mode, _):
                stageFile(relative, in: replacements, mode: mode, over: true, content: &content)
            case .addLink(let relative, let target):
                stageLink(relative, in: new.raw, target: target)
            case .replaceLink(let relative, let target, _):
                stageLink(relative, in: replacements, target: target)
            case .makeFolder, .setMode, .remove, .removeFolder, .setFolderMode:
                true
            }
            if done == false { return step.relative }
        }
        return nil
    }

    /// Where a replacement waits: a swap leaves the old file in its place.
    private var replacements: Int32 { swaps ? old.raw : new.raw }

    private func stageLink(_ relative: String, in folder: Int32, target: String) -> Bool {
        guard let place = Self.makePlace(relative, in: folder), symlinkat(target, place.folder.raw, place.name) == 0
        else { return false }
        if let owner = newOwner { _ = fchownat(place.folder.raw, place.name, owner.uid, owner.gid, AT_SYMLINK_NOFOLLOW) }
        return true
    }

    private func stageFile(
        _ relative: String, in folder: Int32, mode: UInt32, over: Bool, content: inout FileContentCopy
    ) -> Bool {
        guard let place = Self.makePlace(relative, in: folder), let source = look.boxPlace(relative),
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
        guard let place = look.place(relative), let live = ProjectTree.openFile(place.name, in: place.folder.raw),
            let info = ProjectTree.info(live.raw), let names = listXattrNames(live.raw)
        else { return false }
        _ = fchown(file, info.st_uid, info.st_gid)
        return names.filter { $0.hasPrefix("user.") }.allSatisfy { name in
            readXattr(live.raw, name).map { writeXattr(file, name, $0) } ?? false
        }
    }

    /// What root adds to a project belongs to the project's owner.
    private var newOwner: (uid: uid_t, gid: gid_t)? {
        guard geteuid() == 0, let info = ProjectTree.info(look.project) else { return nil }
        return (info.st_uid, info.st_gid)
    }

    /// The folder for `relative` under one of rv's own, made as needed.
    private static func makePlace(_ relative: String, in root: Int32) -> ProjectCopyLook.Place? {
        var parts = relative.split(separator: "/").map(String.init)
        guard let name = parts.popLast(), var folder = ProjectTree.openFolder(".", in: root) else { return nil }
        for part in parts {
            guard mkdirat(folder.raw, part, 0o700) == 0 || errno == EEXIST,
                let next = ProjectTree.openFolder(part, in: folder.raw)
            else { return nil }
            folder = next
        }
        return ProjectCopyLook.Place(folder: folder, name: name)
    }

    // MARK: The project

    /// The name of the first step that failed.
    mutating func apply(_ steps: [ProjectCopyPlan.Step]) -> String? {
        for (index, step) in steps.enumerated() {
            if let fault = WorkspacePublishFaults.commitFault, fault(index, step.relative) { return step.relative }
            if apply(step) == false { return step.relative }
        }
        return nil
    }

    private mutating func apply(_ step: ProjectCopyPlan.Step) -> Bool {
        switch step {
        case .makeFolder(let relative): makeFolder(relative)
        case .addFile(let relative, _), .addLink(let relative, _): add(relative)
        case .replaceFile(let relative, _, let over), .replaceLink(let relative, _, let over):
            swaps ? swap(relative, over: over) : take(relative, expecting: over) && add(relative)
        case .setMode(let relative, let mode, let file): setMode(relative, mode, of: file)
        case .remove(let relative, let file): take(relative, expecting: file)
        case .removeFolder(let relative, let folder): takeFolder(relative, expecting: folder)
        case .setFolderMode(let relative, let mode): setFolderMode(relative, mode)
        }
    }

    private mutating func makeFolder(_ relative: String) -> Bool {
        guard let place = look.place(relative), mkdirat(place.folder.raw, place.name, 0o700) == 0 else { return false }
        undos.append(.removeFolder(relative))
        if let owner = newOwner { _ = fchownat(place.folder.raw, place.name, owner.uid, owner.gid, AT_SYMLINK_NOFOLLOW) }
        return true
    }

    private mutating func add(_ relative: String) -> Bool {
        guard let from = Self.makePlace(relative, in: new.raw), let to = look.place(relative),
            let ours = ProjectTree.info(from.name, in: from.folder.raw),
            Self.move(from, to: to)
        else { return false }
        undos.append(.takeAway(relative, ours: UInt64(ours.st_ino)))
        return true
    }

    /// Swaps the new version in, and looks at what came out: someone may have
    /// written in it, or put another file there, since rv compared it.
    private mutating func swap(_ relative: String, over: ProjectFileStamp) -> Bool {
        guard let mine = Self.makePlace(relative, in: old.raw), let theirs = look.place(relative),
            let ours = ProjectTree.info(mine.name, in: mine.folder.raw),
            rv_linux_rename_swap(mine.folder.raw, mine.name, theirs.folder.raw, theirs.name) == 0
        else { return false }
        undos.append(.swapBack(relative, ours: UInt64(ours.st_ino)))
        return Self.holds(mine, over)
    }

    private mutating func take(_ relative: String, expecting: ProjectFileStamp) -> Bool {
        guard let from = look.place(relative), let to = Self.makePlace(relative, in: old.raw),
            Self.move(from, to: to)
        else { return false }
        undos.append(.putBack(relative))
        return Self.holds(to, expecting)
    }

    private mutating func takeFolder(_ relative: String, expecting: ProjectFileStamp) -> Bool {
        guard let from = look.place(relative), let to = Self.makePlace(relative, in: old.raw),
            Self.move(from, to: to)
        else { return false }
        undos.append(.putBack(relative))
        guard let info = ProjectTree.info(to.name, in: to.folder.raw), UInt64(info.st_ino) == expecting.inode,
            let folder = ProjectTree.openFolder(to.name, in: to.folder.raw)
        else { return false }
        return holdsOnlyRemoved(folder.raw, relative)
    }

    /// Whether nothing came into the folder since rv listed it.
    private func holdsOnlyRemoved(_ folder: Int32, _ relative: String) -> Bool {
        guard case .success(let listing) = ProjectTree.list(folder, device: look.device, isRoot: false),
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

    private mutating func setMode(_ relative: String, _ mode: UInt32, of file: ProjectFileStamp) -> Bool {
        guard let place = look.place(relative), Self.holds(place, file) else { return false }
        undos.append(.setMode(relative, file.mode, of: file.inode))
        return Self.setMode(place, mode)
    }

    private mutating func setFolderMode(_ relative: String, _ mode: UInt32) -> Bool {
        guard let place = look.place(relative), let info = ProjectTree.info(place.name, in: place.folder.raw),
            info.st_mode & S_IFMT == S_IFDIR
        else { return false }
        undos.append(.setMode(relative, info.st_mode & 0o777, of: UInt64(info.st_ino)))
        return Self.setMode(place, mode)
    }

    /// Permission bits only: a shared folder stays set-group-id.
    private static func setMode(_ place: borrowing ProjectCopyLook.Place, _ mode: UInt32) -> Bool {
        guard let info = ProjectTree.info(place.name, in: place.folder.raw) else { return false }
        return fchmodat(place.folder.raw, place.name, info.st_mode & 0o7000 | mode, AT_SYMLINK_NOFOLLOW) == 0
    }

    private static func holds(_ place: borrowing ProjectCopyLook.Place, _ expected: ProjectFileStamp) -> Bool {
        ProjectTree.info(place.name, in: place.folder.raw).flatMap(ProjectFileStamp.init)?
            .holdsContent(of: expected) == true
    }

    /// Never onto a name that is taken.
    private static func move(
        _ from: borrowing ProjectCopyLook.Place, to: borrowing ProjectCopyLook.Place
    ) -> Bool {
        if renameToNewName(from.name, in: from.folder.raw, to: to.name, under: to.folder.raw) == 0 { return true }
        guard errno == EINVAL || errno == ENOTSUP || errno == ENOSYS else { return false }
        // A file system that can't promise that in one step. A second name
        // is refused when it is taken, and a folder can't have one.
        if linkat(from.folder.raw, from.name, to.folder.raw, to.name, 0) == 0 {
            return unlinkat(from.folder.raw, from.name, 0) == 0
        }
        guard errno != EEXIST, ProjectTree.info(to.name, in: to.folder.raw) == nil, errno == ENOENT else { return false }
        return renameat(from.folder.raw, from.name, to.folder.raw, to.name) == 0
    }

    // MARK: Back

    /// Undoes every step, the last first. What could not go back, and where
    /// under the rollback folder it is.
    func undo() -> [(name: String, kept: String)] {
        undos.reversed().compactMap { undo in
            switch undo {
            case .swapBack(let relative, let ours): swapBack(relative, ours) ? nil : (relative, "old/" + relative)
            case .putBack(let relative): putBack(relative) ? nil : (relative, "old/" + relative)
            case .takeAway(let relative, let ours): takeAway(relative, ours) ? nil : (relative, "new/" + relative)
            case .removeFolder(let relative):
                removeFolder(relative) ? nil : (relative, "")
            case .setMode(let relative, let mode, let file):
                restoreMode(relative, mode, of: file) ? nil : (relative, "")
            }
        }
    }

    private func isOurs(_ place: borrowing ProjectCopyLook.Place, _ inode: UInt64) -> Bool {
        ProjectTree.info(place.name, in: place.folder.raw).map { UInt64($0.st_ino) } == inode
    }

    private func swapBack(_ relative: String, _ ours: UInt64) -> Bool {
        guard let mine = Self.makePlace(relative, in: old.raw), let theirs = look.place(relative),
            isOurs(theirs, ours)
        else { return false }
        return rv_linux_rename_swap(mine.folder.raw, mine.name, theirs.folder.raw, theirs.name) == 0
    }

    private func putBack(_ relative: String) -> Bool {
        guard let from = Self.makePlace(relative, in: old.raw), let to = look.place(relative) else { return false }
        return Self.move(from, to: to)
    }

    private func takeAway(_ relative: String, _ ours: UInt64) -> Bool {
        guard let place = look.place(relative) else { return false }
        return isOurs(place, ours) && unlinkat(place.folder.raw, place.name, 0) == 0
    }

    private func removeFolder(_ relative: String) -> Bool {
        guard let place = look.place(relative) else { return false }
        return unlinkat(place.folder.raw, place.name, AT_REMOVEDIR) == 0
    }

    private func restoreMode(_ relative: String, _ mode: UInt32, of file: UInt64) -> Bool {
        guard let place = look.place(relative), isOurs(place, file) else { return false }
        return Self.setMode(place, mode)
    }
}
#endif
