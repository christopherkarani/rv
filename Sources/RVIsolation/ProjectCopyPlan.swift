import RVDomain

/// A name in the project or in rv's copy of it, as one look saw it.
struct ProjectFileStamp: Equatable, Sendable {
    enum Kind: Int64, Sendable {
        case file, folder, link
    }

    struct Moment: Equatable, Sendable {
        var seconds: Int64
        var nanoseconds: Int64
    }

    var kind: Kind
    var device: UInt64
    var inode: UInt64
    var links: UInt64
    /// Permission bits only.
    var mode: UInt32
    var size: Int64
    /// When its content was last written.
    var written: Moment
    /// When anything about it last changed, its names and mode included.
    var changed: Moment

    /// Still the file `earlier` was, with nothing written in it since. A new
    /// name for it, or another mode, leaves its content alone.
    ///
    /// The device's number counts: compare only stamps of one mount. A disk
    /// can have another number the next time it is mounted (`onDevice`).
    func holdsContent(of earlier: ProjectFileStamp) -> Bool {
        kind == earlier.kind && device == earlier.device && inode == earlier.inode
            && size == earlier.size && written == earlier.written
    }

    /// The same stamp, taken before its disk was last mounted.
    func onDevice(_ device: UInt64) -> ProjectFileStamp {
        var stamp = self
        stamp.device = device
        return stamp
    }
}

/// One name when the box opened: in the project, and in the copy.
struct ProjectBaseline: Equatable, Sendable {
    var project: ProjectFileStamp
    var copy: ProjectFileStamp
    /// What a git index had staged (`GitIndex`). Nil for any other file.
    var staged: String?
}

/// What the project has under a name now.
enum ProjectName: Equatable, Sendable {
    case missing
    case found(ProjectFileStamp)
    /// A folder on the way to it is something else now, or can't be read.
    case outOfReach
}

/// A folder of the project, read to see whether it may go as a whole.
struct ProjectFolderNames: Equatable, Sendable {
    var names: [String]
    /// The build folders and caches among `names`, which no copy holds.
    var buildFolders: Set<String> = []
    /// Another checkout of a repository (`git worktree add`): the copy holds
    /// it empty, so its files were never the agent's to remove.
    var isOtherCheckout = false
}

/// The two folders a closing box is about.
enum ProjectSide: Sendable {
    case project, box
}

/// The project as the planner asks about it.
struct ProjectCopyFacts {
    var project: (String) -> ProjectName
    /// Whether the box and the project hold the same bytes (or link target)
    /// under a name. Nil when either can't be read.
    var sameContent: (String) -> Bool?
    /// What the git index under a name has staged now (`GitIndex`). Nil when
    /// it can't be read as one.
    var staged: (String, ProjectSide) -> String?
    var folder: (String) -> ProjectFolderNames?
    /// Whether a folder of the project takes `a` and `A` for one name.
    var foldsCase: (String) -> Bool
    var shouldStop: () -> Bool
}

/// The box's copy of the project, read at the end.
struct ProjectCopyTree: Equatable, Sendable {
    var entries: [String: ProjectFileStamp] = [:]
    /// Where each link points.
    var targets: [String: String] = [:]
    /// Folders that never come home, so not in `entries`: builds, and other
    /// checkouts of a repository. Those are entries too, without what they
    /// hold.
    var buildFolders: [String] = []
    var otherCheckouts: [String] = []
}

/// What publishing does to the project, in the order it is done.
struct ProjectCopyPlan: Equatable, Sendable {
    enum Step: Equatable, Sendable {
        case makeFolder(String)
        case addFile(String, mode: UInt32)
        case addLink(String, target: String)
        /// Takes the place of the file (or link) that `over` describes.
        case replaceFile(String, mode: UInt32, over: ProjectFileStamp)
        case replaceLink(String, target: String, over: ProjectFileStamp)
        case setMode(String, mode: UInt32, of: ProjectFileStamp)
        case remove(String, ProjectFileStamp)
        /// A folder and all it holds: only names in `removed`, and build
        /// folders.
        case removeFolder(String, ProjectFileStamp)
        case setFolderMode(String, mode: UInt32)

        var relative: String {
            switch self {
            case .makeFolder(let relative), .addFile(let relative, _), .addLink(let relative, _),
                .replaceFile(let relative, _, _), .replaceLink(let relative, _, _), .setMode(let relative, _, _),
                .remove(let relative, _), .removeFolder(let relative, _), .setFolderMode(let relative, _):
                relative
            }
        }
    }

    var steps: [Step] = []
    /// Everything that goes, by name, as the project had it.
    var removed: [String: ProjectFileStamp] = [:]
}

enum ProjectCopyPlanning: Equatable, Sendable {
    case steps(ProjectCopyPlan)
    case refused([WorkspacePublishRejection])
    case stopped
}

/// Decides what a closing box changes in the project, for a copy that lives
/// beside a project everyone can still work in (Linux). Three trees decide
/// it: the project when the box opened, the box now, and the project now.
///
/// Only what the box changed is written. What you changed since the box
/// opened is never written over: a name both changed, with different
/// content, refuses the publish, and what the box removed stays when you
/// changed it. Git looks and takes notes in a folder in use, which changes
/// its files: a git index counts by what it has staged, and where both sides
/// have notes, yours stay (`GitNotes`).
///
/// Nothing here writes; the project is read through `facts`.
struct ProjectCopyPlanner {
    let baseline: [String: ProjectBaseline]
    let box: ProjectCopyTree
    let facts: ProjectCopyFacts

    private var folders: [String: UInt32] = [:]
    private var folderModes: [String: UInt32] = [:]
    private var writes: [ProjectCopyPlan.Step] = []
    private var removed: [String: ProjectFileStamp] = [:]
    private var removedFolders: [String: ProjectFileStamp] = [:]
    private var refusals: [String: WorkspacePublishRejection.Reason] = [:]

    static func plan(
        baseline: [String: ProjectBaseline], box: ProjectCopyTree, facts: ProjectCopyFacts
    ) -> ProjectCopyPlanning {
        guard let found = decide(baseline: baseline, box: box, facts: facts) else { return .stopped }
        return found.refusals.isEmpty ? .steps(found.plan) : .refused(found.refusals)
    }

    /// Everything the box changed: what can land, and what can't, by name.
    /// Nothing lands while anything can't. Nil when it was told to stop.
    static func decide(
        baseline: [String: ProjectBaseline], box: ProjectCopyTree, facts: ProjectCopyFacts
    ) -> (plan: ProjectCopyPlan, refusals: [WorkspacePublishRejection])? {
        var planner = ProjectCopyPlanner(baseline: baseline, box: box, facts: facts)
        return planner.run()
    }

    private init(baseline: [String: ProjectBaseline], box: ProjectCopyTree, facts: ProjectCopyFacts) {
        self.baseline = baseline
        self.box = box
        self.facts = facts
    }

    private mutating func run() -> (plan: ProjectCopyPlan, refusals: [WorkspacePublishRejection])? {
        let links = WorkspaceLinkTable(box.targets)
        for (relative, now) in box.entries.sorted(by: { Self.shallower($0.key, $1.key) }) {
            if facts.shouldStop() { return nil }
            let before = baseline[relative]
            if let before, untouched(relative, now, since: before) { continue }
            if now.kind == .folder {
                decideFolder(relative, now: now, before: before)
            } else {
                decideFile(relative, now: now, before: before, links: links)
            }
        }
        for (relative, before) in baseline where box.entries[relative] == nil {
            if facts.shouldStop() { return nil }
            decideMissing(relative, before: before)
        }
        let gone = wholeFolders()
        refuseCaseTwins(gone)
        if facts.shouldStop() { return nil }
        return (ordered(gone), refusals.sorted { $0.key < $1.key }.map {
            WorkspacePublishRejection(relative: $0.key, reason: $0.value)
        })
    }

    // MARK: One name

    /// By the box. A folder's own times change with every name in it: only its
    /// mode counts.
    private func untouched(_ relative: String, _ now: ProjectFileStamp, since before: ProjectBaseline) -> Bool {
        if now.kind == .folder, before.copy.kind == .folder { return now.mode == before.copy.mode }
        return now == before.copy || now.mode == before.copy.mode && stagesTheSame(relative, .box, as: before)
    }

    private func stagesTheSame(_ relative: String, _ side: ProjectSide, as before: ProjectBaseline) -> Bool {
        before.staged != nil && facts.staged(relative, side) == before.staged
    }

    private mutating func decideFolder(_ relative: String, now: ProjectFileStamp, before: ProjectBaseline?) {
        switch facts.project(relative) {
        case .missing:
            // One you removed comes back only with something in it
            // (`makeFolders`).
            if before == nil { makeFolders(downTo: relative) }
        case .found(let live) where live.kind == .folder:
            guard let before, before.copy.kind == .folder, live.mode == before.project.mode, live.mode != now.mode
            else { return }
            folderModes[relative] = now.mode
        case .found(let live):
            refuse(relative, unchanged(relative, live, since: before) ? .kindChanged : .changedInProject)
        case .outOfReach:
            if before == nil { refuse(relative, .changedInProject) }
        }
    }

    private mutating func decideFile(
        _ relative: String, now: ProjectFileStamp, before: ProjectBaseline?, links: WorkspaceLinkTable
    ) {
        switch facts.project(relative) {
        case .outOfReach:
            refuse(relative, .changedInProject)
        case .missing:
            guard allowed(relative, links: links) else { return }
            makeFolders(downTo: relative.folderOfRelativePath)
            if let target = box.targets[relative] {
                writes.append(.addLink(relative, target: target))
            } else {
                writes.append(.addFile(relative, mode: now.mode))
            }
        case .found(let live) where live.kind != now.kind:
            refuse(relative, unchanged(relative, live, since: before) ? .kindChanged : .changedInProject)
        case .found(let live):
            decideFile(relative, now: now, before: before, live: live, links: links)
        }
    }

    private mutating func decideFile(
        _ relative: String, now: ProjectFileStamp, before: ProjectBaseline?, live: ProjectFileStamp,
        links: WorkspaceLinkTable
    ) {
        guard let same = facts.sameContent(relative) else {
            refuse(relative, .unreadable)
            return
        }
        // Your mode stays unless only the box changed it.
        let mode = if let before, before.copy.mode != now.mode, before.project.mode == live.mode {
            now.mode
        } else {
            live.mode
        }
        if same {
            guard now.kind == .file, mode != live.mode else { return }
            // Its other names share the mode, so a file that has them is
            // replaced instead.
            writes.append(live.links > 1
                ? .replaceFile(relative, mode: mode, over: live) : .setMode(relative, mode: mode, of: live))
            return
        }
        guard unchanged(relative, live, since: before) else {
            if GitNotes.isNote(relative) == false { refuse(relative, .changedInProject) }
            return
        }
        guard allowed(relative, links: links) else { return }
        if let target = box.targets[relative] {
            writes.append(.replaceLink(relative, target: target, over: live))
        } else {
            writes.append(.replaceFile(relative, mode: mode, over: live))
        }
    }

    private mutating func decideMissing(_ relative: String, before: ProjectBaseline) {
        // Gone already, or behind something of yours.
        guard case .found(let live) = facts.project(relative) else { return }
        if live.kind == .folder {
            if before.project.kind == .folder { removedFolders[relative] = live }
        } else if unchanged(relative, live, since: before) {
            removed[relative] = live
        }
    }

    /// By you.
    private func unchanged(_ relative: String, _ live: ProjectFileStamp, since before: ProjectBaseline?) -> Bool {
        guard let before else { return false }
        if live.kind == .folder { return before.project.kind == .folder }
        return live.holdsContent(of: before.project)
            || live.kind == .file && stagesTheSame(relative, .project, as: before)
    }

    /// Only links are judged: a new one, or one the box pointed elsewhere.
    private mutating func allowed(_ relative: String, links: WorkspaceLinkTable) -> Bool {
        guard let target = box.targets[relative],
            workspaceSymlinkTargetStaysInside(link: relative, target: target, links: links) == false
        else { return true }
        refuse(relative, .symlinkEscapesWorkspace)
        return false
    }

    private mutating func refuse(_ relative: String, _ reason: WorkspacePublishRejection.Reason) {
        refusals[relative] = reason
    }

    /// `relative` and the folders above it that the project lacks.
    private mutating func makeFolders(downTo relative: String) {
        var folder = relative
        while folder.isEmpty == false, folders[folder] == nil, facts.project(folder) == .missing {
            folders[folder] = box.entries[folder]?.mode ?? 0o755
            folder = folder.folderOfRelativePath
        }
    }

    // MARK: Whole folders, and names that differ by case

    /// The removed folders that hold nothing but what goes with them. Any
    /// other folder stays, with your files in it.
    private func wholeFolders() -> Set<String> {
        var whole = Set<String>()
        for relative in removedFolders.keys.sorted(by: { Self.shallower($1, $0) }) {
            guard let held = facts.folder(relative), held.isOtherCheckout == false else { continue }
            let goes = held.names.allSatisfy { name in
                let child = relative + "/" + name
                return held.buildFolders.contains(name) || removed[child] != nil || whole.contains(child)
            }
            if goes { whole.insert(relative) }
        }
        return whole
    }

    /// In a folder that takes `a` and `A` for one name, writing or removing
    /// one of them hits the other. Refused rather than sorted out.
    private mutating func refuseCaseTwins(_ gone: Set<String>) {
        var touched: [String: [String]] = [:]
        let names = writes.map(\.relative) + Array(folders.keys) + Array(removed.keys) + Array(gone)
        for relative in names { touched[Self.folded(relative), default: []].append(relative) }
        guard touched.isEmpty == false else { return }
        var twins = Set<String>()
        for relative in Set(box.entries.keys).union(baseline.keys) {
            guard let same = touched[Self.folded(relative)] else { continue }
            twins.formUnion(same.filter { $0 != relative })
        }
        for relative in twins where facts.foldsCase(relative.folderOfRelativePath) {
            refuse(relative, .caseCollision)
        }
    }

    private static func folded(_ relative: String) -> String {
        let folder = relative.folderOfRelativePath
        return folder + "/" + relative.dropFirst(folder.isEmpty ? 0 : folder.count + 1).lowercased()
    }

    private static func shallower(_ left: String, _ right: String) -> Bool {
        let depths = (left.utf8.count { $0 == UInt8(ascii: "/") }, right.utf8.count { $0 == UInt8(ascii: "/") })
        return depths.0 == depths.1 ? left < right : depths.0 < depths.1
    }

    private func ordered(_ gone: Set<String>) -> ProjectCopyPlan {
        func survives(_ relative: String) -> Bool { gone.contains(relative.folderOfRelativePath) == false }
        var steps = folders.keys.sorted(by: Self.shallower).map(ProjectCopyPlan.Step.makeFolder)
        steps += writes
        steps += removed.sorted { $0.key < $1.key }.filter { survives($0.key) }.map { .remove($0.key, $0.value) }
        steps += gone.sorted().filter(survives).compactMap { relative in
            removedFolders[relative].map { .removeFolder(relative, $0) }
        }
        // Deepest first, and last: a folder stays writable until then.
        steps += folderModes.merging(folders) { _, new in new }.sorted { Self.shallower($1.key, $0.key) }
            .map { .setFolderMode($0.key, mode: $0.value) }
        var all = removed
        for relative in gone { all[relative] = removedFolders[relative] }
        return ProjectCopyPlan(steps: steps, removed: all)
    }
}
