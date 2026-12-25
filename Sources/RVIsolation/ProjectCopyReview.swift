#if os(Linux)
import Foundation
import Glibc
import RVDomain
import RVIsolationCore

/// What a box would bring home to a project that stayed in use, for the
/// review. The planner that lands it decides (`ProjectCopyPlanner`), so what
/// is shown is what happens. What you did in the project meanwhile is only
/// named where the box changed the same file.
struct ProjectCopyReview {
    typealias Failure = BoxHomecomingScan.Failure

    private let project: String
    private let boxRoot: String
    private let look: ProjectCopyLook
    private let facts: ProjectCopyFacts
    private let box: ProjectCopyTree

    /// `recovery` says where both trees are, and what they held at first.
    static func review(_ recovery: ProjectCopyRecovery, startedAt: Date) -> Result<BoxReview, Failure> {
        let boxRoot = recovery.copy.path
        guard let copy = recovery.open(ProjectCopyBoundary.copyPrefix), let made = ProjectTree.info(copy.raw) else {
            return .failure(.unreadable(boxRoot))
        }
        guard let folder = recovery.openProject(), let live = ProjectTree.info(folder.raw) else {
            return .failure(.unreadable(recovery.project))
        }
        guard let baseline = recovery.baseline(project: UInt64(live.st_dev), copy: UInt64(made.st_dev)) else {
            return .failure(.unreadable(recovery.snapshotPath))
        }
        let tree: ProjectCopyTree
        let leftOut: [ProjectLeftOut]
        switch ProjectTree.read(copy.raw) {
        case .failure(.tooDeep(let name)), .failure(.failed(let name, _)):
            return .failure(.unreadable(boxRoot + "/" + name))
        case .failure(.cancelled), .failure(.diskFull): return .failure(.unreadable(boxRoot))
        case .success(let read): (tree, leftOut) = read
        }
        guard tree.entries.count <= BoxHomecomingScan.maxEntries else {
            return .failure(.tooLarge(BoxHomecomingScan.maxEntries))
        }
        let look = ProjectCopyLook(
            project: LiveProject(folder: folder.raw, device: UInt64(live.st_dev)), box: copy.raw)
        return ProjectCopyReview(project: recovery.project, boxRoot: boxRoot, look: look, box: tree)
            .run(baseline: baseline, leftOut: leftOut, startedAt: startedAt)
    }

    private init(project: String, boxRoot: String, look: ProjectCopyLook, box: ProjectCopyTree) {
        self.project = project
        self.boxRoot = boxRoot
        self.look = look
        self.box = box
        var facts = look.facts
        let same = facts.sameContent
        facts.sameContent = { relative in
            guard let holds = same(relative) else { return nil }
            // A key rv masked is no change of the box's.
            return holds || BoxCopySecretMask.differsOnlyByMask(
                relative, savedPath: project + "/" + relative, boxPath: boxRoot + "/" + relative)
        }
        self.facts = facts
    }

    private func run(
        baseline: [String: ProjectBaseline], leftOut: [ProjectLeftOut], startedAt: Date
    ) -> Result<BoxReview, Failure> {
        guard let (plan, refusals) = ProjectCopyPlanner.decide(baseline: baseline, box: box, facts: facts) else {
            return .failure(.unreadable(project))
        }
        let replacedBySpecial = Set(leftOut.map(\.relative)).intersection(baseline.keys)
        var changes = landing(plan).filter { replacedBySpecial.contains($0.relative) == false }
        for refusal in refusals {
            guard let change = refused(refusal) else { return .failure(.unreadable(project + "/" + refusal.relative)) }
            changes.append(change)
        }
        for name in leftOut {
            guard name.reason == .special else { return .failure(.unreadable(boxRoot + "/" + name.relative)) }
            changes.append(BoxPathChange(
                relative: name.relative,
                kind: replacedBySpecial.contains(name.relative) ? .kindChanged : .cannotComeHome(.special),
                saved: nil, box: BoxHomecomingScan.entry(at: boxRoot + "/" + name.relative)))
        }
        var names = Set(box.entries.keys).union(baseline.keys)
        for change in changes where change.kind == .bothKept {
            names.formUnion(siblings(of: change.relative))
        }
        var review = BoxHomecoming.review(changes, names: names, startedAt: startedAt)
        review.buildOutput = box.buildFolders.filter { facts.project($0) == .missing }.sorted()
        review.checkouts = box.otherCheckouts.sorted()
        return .success(review)
    }

    // MARK: What lands

    private func landing(_ plan: ProjectCopyPlan) -> [BoxPathChange] {
        var made = Set<String>()
        var changes: [BoxPathChange] = []
        for step in plan.steps {
            switch step {
            case .makeFolder(let relative):
                made.insert(relative)
                changes.append(change(relative, .added))
            case .addFile(let relative, _), .addLink(let relative, _):
                changes.append(change(
                    relative,
                    BoxHomecomingApply.isUnfinishedCopy(relative) ? .cannotComeHome(.unfinishedCopy) : .added))
            case .replaceFile(let relative, _, let over), .replaceLink(let relative, _, let over):
                changes.append(change(relative, .changed, saved: over))
            case .setMode(let relative, _, let file):
                var mode = change(relative, .changed, saved: file)
                mode.lines = .zero
                changes.append(mode)
            case .setFolderMode(let relative, _) where made.contains(relative) == false:
                changes.append(change(relative, .changed, saved: stamp(facts.project(relative))))
            case .setFolderMode, .remove, .removeFolder:
                break
            }
        }
        return changes + plan.removed.map { change($0.key, .removed, saved: $0.value) }
    }

    // MARK: What can't

    /// Nil where rv could not read the file.
    private func refused(_ refusal: WorkspacePublishRejection) -> BoxPathChange? {
        let relative = refusal.relative
        let live = stamp(facts.project(relative))
        switch refusal.reason {
        case .unreadable:
            return nil
        case .symlinkEscapesWorkspace:
            return change(relative, .cannotComeHome(.linkLeavesProject), saved: live)
        case .changedInProject:
            guard let live, let now = box.entries[relative], live.kind == now.kind, now.kind != .folder else {
                return change(relative, .kindChanged, saved: live)
            }
            return change(relative, .bothKept, saved: live)
        case .kindChanged, .inodeChanged, .unexpectedNameInRemovedDirectory, .caseCollision, .unsupportedFileType,
            .projectMoved, .programsLeft:
            return change(relative, .kindChanged, saved: live)
        }
    }

    // MARK: One name

    private func stamp(_ name: ProjectName) -> ProjectFileStamp? {
        if case .found(let stamp) = name { stamp } else { nil }
    }

    private func change(
        _ relative: String, _ kind: BoxPathChange.Kind, saved: ProjectFileStamp? = nil
    ) -> BoxPathChange {
        let now = kind == .removed ? nil : box.entries[relative]
        var lines: BoxLineCount?
        if saved?.kind ?? .file == .file, now?.kind ?? .file == .file, saved != nil || now != nil {
            lines = BoxHomecomingScan.counted(
                old: saved.map { UInt64(max(0, $0.size)) }, saved.map { _ in project + "/" + relative },
                new: now.map { UInt64(max(0, $0.size)) }, now.map { _ in boxRoot + "/" + relative })
        }
        return BoxPathChange(
            relative: relative, kind: kind, saved: saved.map { entry($0, target: nil) },
            box: now.map { entry($0, target: box.targets[relative]) }, lines: lines)
    }

    private func entry(_ stamp: ProjectFileStamp, target: String?) -> BoxTreeEntry {
        let kind: BoxTreeEntry.Kind = switch stamp.kind {
        case .file: .file
        case .folder: .directory
        case .link: .symlink(target: target ?? "")
        }
        return BoxTreeEntry(
            kind: kind, size: UInt64(max(0, stamp.size)), mode: UInt16(truncatingIfNeeded: stamp.mode),
            changedAt: max(stamp.written.date, stamp.changed.date))
    }

    /// Every name in the folder that `relative` is in, in the project.
    private func siblings(of relative: String) -> [String] {
        let folder = relative.folderOfRelativePath
        if folder.isEmpty {
            guard case .success(let listing) = ProjectTree.list(
                look.project.folder, device: look.project.device, isRoot: true)
            else { return [] }
            return listing.entries.map(\.name) + listing.leftOut.map(\.name) + listing.buildFolders
        }
        return facts.folder(folder)?.names.map { folder + "/" + $0 } ?? []
    }
}

extension ProjectFileStamp.Moment {
    fileprivate var date: Date {
        Date(timeIntervalSince1970: TimeInterval(seconds) + TimeInterval(nanoseconds) / 1e9)
    }
}
#endif
