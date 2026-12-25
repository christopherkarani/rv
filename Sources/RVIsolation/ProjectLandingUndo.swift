#if os(Linux)
import CRVLinux
import Glibc
import RVIsolationCore

/// Takes a landing back: one that failed a moment ago, or one that a crash
/// or a power cut stopped.
///
/// How far it got is read from the names themselves, never assumed: rv's own
/// files are known by their inode, size and time. A name someone changed
/// since is theirs now. Nothing is written over it, and what the landing had
/// taken from it is kept.
struct ProjectLandingUndo: ~Copyable {
    /// A name that does not go back to what it was.
    struct Left: Equatable {
        var relative: String
        /// Where, under the rollback folder, the earlier version is. Nil
        /// when there was none.
        var kept: String?
    }

    private enum Way: Equatable {
        case nothing
        /// The project has rv's file and had none before.
        case takeOut(ProjectFileStamp)
        /// The project has nothing, and `old/` has what was there.
        case giveBack
        /// The project has rv's file, and `old/` has what was there.
        case swapBack(ProjectFileStamp)
        case removeFolder
        case setMode(UInt32)
        case changed(kept: Bool)
    }

    let project: LiveProject
    let record: ProjectLandingRecord
    private let new: OwnedDescriptor
    private let old: OwnedDescriptor
    /// Whether to swap names where the file system can; a test says no.
    private let swaps: Bool

    init?(project: LiveProject, record: ProjectLandingRecord, rollback: borrowing ProjectRollback, swaps: Bool = true) {
        guard let new = rollback.part(ProjectRollback.new), let old = rollback.part(ProjectRollback.old) else {
            return nil
        }
        self.project = project
        // Another mount of the same disk may have another number.
        self.record = record.onDevice(project.device)
        self.new = new
        self.old = old
        self.swaps = swaps
    }

    /// The names that someone changed since the landing did. Writes nothing.
    func changed() -> [Left] {
        var gone: Set<String> = []
        var left: [Left] = []
        for step in record.steps.reversed() {
            switch way(back: step, gone: gone) {
            case .takeOut, .removeFolder: gone.insert(step.relative)
            case .giveBack: gone.remove(step.relative)
            case .changed(let kept): left.append(Self.left(step.relative, kept: kept))
            case .nothing, .swapBack, .setMode: break
            }
        }
        return left
    }

    /// Undoes every step that was done, the last first. What it could not.
    func run() -> [Left] {
        record.steps.reversed().compactMap { step in
            let relative = step.relative
            WorkspacePublishFaults.reached?(.undoing(relative))
            return switch way(back: step, gone: []) {
            case .nothing: nil
            case .takeOut(let ours): takeOut(relative, ours) ? nil : Self.left(relative, kept: false)
            case .giveBack: giveBack(relative) ? nil : Self.left(relative, kept: true)
            case .swapBack(let ours): swapBack(relative, ours) ? nil : Self.left(relative, kept: true)
            case .removeFolder: removeFolder(relative) ? nil : Self.left(relative, kept: false)
            case .setMode(let mode): setMode(relative, mode) ? nil : Self.left(relative, kept: false)
            case .changed(let kept): Self.left(relative, kept: kept)
            }
        }
    }

    private static func left(_ relative: String, kept: Bool) -> Left {
        Left(relative: relative, kept: kept ? ProjectRollback.old + "/" + relative : nil)
    }

    // MARK: Where a step stands

    private enum Name {
        case missing
        case ours
        case oursChanged
        case other
        case outOfReach
    }

    private func name(_ relative: String, ours: ProjectFileStamp) -> Name {
        switch project.reach(relative) {
        case .missing: return .missing
        case .outOfReach: return .outOfReach
        case .there(let place):
            guard let info = place.info else { return errno == ENOENT ? .missing : .outOfReach }
            guard let stamp = ProjectFileStamp(info), stamp.inode == ours.inode, stamp.kind == ours.kind else {
                return .other
            }
            return stamp.holdsContent(of: ours) ? .ours : .oursChanged
        }
    }

    /// `gone` are the names that the steps after this one leave free once
    /// they are undone.
    private func way(back step: ProjectLandingRecord.Step, gone: Set<String>) -> Way {
        switch step {
        case .add(let relative, let ours):
            switch name(relative, ours: ours) {
            case .ours: return .takeOut(ours)
            case .oursChanged: return .changed(kept: false)
            // Never landed, or landed and removed since.
            case .missing: return .nothing
            // With rv's file still waiting, the name was taken before it.
            case .other, .outOfReach: return holds(new, relative, ours) ? .nothing : .changed(kept: false)
            }
        case .replace(let relative, let ours):
            let kept = holdsEarlier(relative, ours)
            switch name(relative, ours: ours) {
            case .ours: return kept ? .swapBack(ours) : .changed(kept: false)
            case .oursChanged: return .changed(kept: kept)
            case .missing: return kept ? canReturn(relative) : .nothing
            case .other, .outOfReach: return kept ? .changed(kept: true) : .nothing
            }
        case .take(let relative):
            guard ProjectTree.place(relative, under: old.raw)?.info != nil else { return .nothing }
            return gone.contains(relative) ? .giveBack : canReturn(relative)
        case .makeFolder(let relative, let ours):
            guard let place = project.place(relative), let info = place.info, info.st_mode & S_IFMT == S_IFDIR,
                UInt64(info.st_ino) == ours, isEmpty(place, relative, gone: gone)
            else { return .nothing }
            return .removeFolder
        case .setMode(let relative, let from, let to, let file):
            guard let info = project.place(relative)?.info, UInt64(info.st_ino) == file, info.st_mode & 0o777 == to
            else { return .nothing }
            return .setMode(from)
        }
    }

    private func holds(_ folder: borrowing OwnedDescriptor, _ relative: String, _ ours: ProjectFileStamp) -> Bool {
        ProjectTree.place(relative, under: folder.raw)?.stamp?.inode == ours.inode
    }

    /// Whether `old/` has what was under the name. Where names are swapped
    /// rv's own file waits there until its turn.
    private func holdsEarlier(_ relative: String, _ ours: ProjectFileStamp) -> Bool {
        ProjectTree.place(relative, under: old.raw)?.info.map { UInt64($0.st_ino) != ours.inode } ?? false
    }

    /// Whether the name is free, in a folder that is still there.
    private func canReturn(_ relative: String) -> Way {
        guard let place = project.place(relative), place.info == nil, errno == ENOENT else {
            return .changed(kept: true)
        }
        return .giveBack
    }

    /// A folder with something of yours in it stays.
    private func isEmpty(_ place: borrowing ProjectTree.Place, _ relative: String, gone: Set<String>) -> Bool {
        guard let folder = ProjectTree.openFolder(place.name, in: place.folder.raw),
            case .names(let names) = directoryNames(folder.raw)
        else { return false }
        return names.allSatisfy { bytes in
            String(validating: bytes, as: UTF8.self).map { gone.contains(relative + "/" + $0) } ?? false
        }
    }

    // MARK: Going back

    private func takeOut(_ relative: String, _ ours: ProjectFileStamp) -> Bool {
        guard let theirs = project.place(relative), let mine = ProjectTree.place(relative, under: new.raw, making: true)
        else { return false }
        // Both names, where the file could only get its new one as a second.
        if holds(new, relative, ours) { return unlinkat(theirs.folder.raw, theirs.name, 0) == 0 }
        guard ProjectTree.move(theirs, to: mine) else { return false }
        if mine.stamp?.holdsContent(of: ours) == true { return true }
        // Someone wrote in it as it went.
        _ = ProjectTree.move(mine, to: theirs)
        return false
    }

    private func giveBack(_ relative: String) -> Bool {
        guard let mine = ProjectTree.place(relative, under: old.raw), let theirs = project.place(relative) else {
            return false
        }
        return ProjectTree.move(mine, to: theirs)
    }

    private func swapBack(_ relative: String, _ ours: ProjectFileStamp) -> Bool {
        guard let mine = ProjectTree.place(relative, under: old.raw), let theirs = project.place(relative) else {
            return false
        }
        guard swaps, rv_linux_rename_swap(mine.folder.raw, mine.name, theirs.folder.raw, theirs.name) == 0 else {
            // In one step too, but blind to a write that comes just before it.
            return theirs.stamp?.holdsContent(of: ours) == true
                && renameat(mine.folder.raw, mine.name, theirs.folder.raw, theirs.name) == 0
        }
        if mine.stamp?.holdsContent(of: ours) == true { return true }
        _ = rv_linux_rename_swap(mine.folder.raw, mine.name, theirs.folder.raw, theirs.name)
        return false
    }

    private func removeFolder(_ relative: String) -> Bool {
        guard let place = project.place(relative) else { return false }
        return unlinkat(place.folder.raw, place.name, AT_REMOVEDIR) == 0 || errno == ENOTEMPTY
    }

    private func setMode(_ relative: String, _ mode: UInt32) -> Bool {
        guard let place = project.place(relative) else { return false }
        return ProjectTree.setMode(place, mode)
    }
}

extension ProjectLandingRecord {
    fileprivate func onDevice(_ device: UInt64) -> ProjectLandingRecord {
        ProjectLandingRecord(steps: steps.map { step in
            switch step {
            case .add(let relative, let ours): .add(relative, ours: ours.onDevice(device))
            case .replace(let relative, let ours): .replace(relative, ours: ours.onDevice(device))
            case .makeFolder, .take, .setMode: step
            }
        })
    }
}
#endif
