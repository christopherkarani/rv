import RVDomain
import Testing
@testable import RVIsolation

/// What a closing box may change in a project that stayed in use (Linux):
/// the project at the start, the box now, and the project now decide it.
@Suite("Project copy plan")
struct ProjectCopyPlanTests {
    @Test func nothingChangedIsNoSteps() {
        let world = PlanWorld(["a": .file("1"), "d": .folder(), "d/l": .link("../a")])
        #expect(world.steps() == [])
    }

    @Test func aFileTheBoxWroteReplacesYours() {
        var world = PlanWorld(["a": .file("1")])
        world.box["a"] = .file("2", at: 1)
        #expect(world.steps() == ["replaceFile a 644"])
    }

    @Test func whatYouChangedAndTheBoxDidNotStays() {
        var world = PlanWorld(["a": .file("1"), "b": .file("1"), "c": .file("1"), "d": .folder(0o755)])
        world.project["a"] = .file("mine", at: 1)
        world.project["b"] = nil
        world.project["c"] = .link("a", at: 1)
        world.project["d"] = .folder(0o700)
        world.project["new"] = .file("mine", at: 1)
        #expect(world.steps() == [])
    }

    @Test func oneFileChangedOnBothSidesRefusesThePublish() {
        var world = PlanWorld(["a": .file("1"), "b": .file("1")])
        world.box["a"] = .file("box", at: 1)
        world.box["b"] = .file("box", at: 1)
        world.project["a"] = .file("mine", at: 1)
        #expect(world.refusals() == ["a": .changedInProject])
    }

    @Test func bothSidesArrivingAtTheSameContentIsFine() {
        var world = PlanWorld(["a": .file("1"), "l": .link("a")])
        world.box["a"] = .file("same", at: 1)
        world.project["a"] = .file("same", at: 2)
        world.box["l"] = .link("b", at: 1)
        world.project["l"] = .link("b", at: 2)
        world.box["n"] = .file("same", at: 1)
        world.project["n"] = .file("same", at: 2)
        #expect(world.steps() == [])
    }

    @Test func aNewNameYouAlsoMadeRefuses() {
        var world = PlanWorld(["a": .file("1")])
        world.box["n"] = .file("box", at: 1)
        world.project["n"] = .file("mine", at: 1)
        #expect(world.refusals() == ["n": .changedInProject])
    }

    @Test func aFileYouRemovedComesBackWithTheBoxsWork() {
        var world = PlanWorld(["d": .folder(0o750), "d/a": .file("1")])
        world.box["d/a"] = .file("2", at: 1)
        world.project["d"] = nil
        world.project["d/a"] = nil
        #expect(world.steps() == ["makeFolder d", "addFile d/a 644", "setFolderMode d 750"])
    }

    @Test func aFolderYouRemovedStaysRemovedWhenTheBoxOnlySeesItEmpty() {
        var world = PlanWorld(["d": .folder(0o750), "d/a": .file("1")])
        world.box["d"] = .folder(0o700)
        world.project["d"] = nil
        world.project["d/a"] = nil
        #expect(world.steps() == [])
    }

    @Test func aRemovedFileGoesUnlessYouChangedIt() {
        var world = PlanWorld(["a": .file("1"), "b": .file("1"), "c": .file("1"), "l": .link("a")])
        for name in ["a", "b", "c", "l"] { world.box[name] = nil }
        world.project["b"] = .file("mine", at: 1)
        world.project["c"] = nil
        #expect(world.steps() == ["remove a", "remove l"])
    }

    @Test func aFileYouOnlyRenamedElsewhereStillGoes() {
        // Linking or renaming moves the change time, not the content's.
        var world = PlanWorld(["a": .file("1")])
        world.box["a"] = nil
        world.project["a"]?.changed = 9
        world.project["a"]?.links = 2
        #expect(world.steps() == ["remove a"])
    }

    @Test func aRemovedFolderGoesWhole() {
        var world = PlanWorld(["d": .folder(), "d/e": .folder(), "d/e/a": .file("1"), "d/b": .file("1")])
        for name in ["d", "d/e", "d/e/a", "d/b"] { world.box[name] = nil }
        #expect(world.steps() == ["removeFolder d"])
    }

    @Test func aRemovedFolderKeepsWhatYouPutInIt() {
        var world = PlanWorld(["d": .folder(), "d/a": .file("1"), "d/e": .folder(), "d/e/b": .file("1")])
        for name in ["d", "d/a", "d/e", "d/e/b"] { world.box[name] = nil }
        world.project["d/mine"] = .file("mine", at: 1)
        #expect(world.steps() == ["remove d/a", "removeFolder d/e"])
    }

    @Test func aRemovedFolderTakesItsBuildFoldersAlong() {
        var world = PlanWorld(["d": .folder(), "d/package.json": .file("{}")])
        world.box["d"] = nil
        world.box["d/package.json"] = nil
        world.buildFolders["d"] = ["node_modules"]
        #expect(world.steps() == ["removeFolder d"])
    }

    @Test func anotherCheckoutIsNeverRemoved() {
        var world = PlanWorld(["d": .folder(), "tree": .folder()])
        world.box["tree"] = nil
        world.checkouts = ["tree"]
        #expect(world.steps() == [])
    }

    @Test func aFileThatBecameAFolderRefuses() {
        var world = PlanWorld(["a": .file("1"), "d": .folder(), "e": .file("1")])
        world.box["a"] = .folder()
        world.box["a/b"] = .file("2", at: 1)
        world.box["d"] = .file("2", at: 1)
        #expect(world.refusals()["a"] == .kindChanged)
        #expect(world.refusals()["d"] == .kindChanged)
        world.project["e"] = .folder()
        world.box["e"] = .file("2", at: 1)
        #expect(world.refusals()["e"] == .changedInProject)
    }

    @Test func newFoldersAreMadeFirstAndGetTheirModeLast() {
        var world = PlanWorld(["a": .file("1")])
        world.box["d"] = .folder(0o555)
        world.box["d/e"] = .folder(0o700)
        world.box["d/e/f"] = .file("2", mode: 0o755, at: 1)
        #expect(world.steps() == [
            "makeFolder d", "makeFolder d/e", "addFile d/e/f 755", "setFolderMode d/e 700", "setFolderMode d 555",
        ])
    }

    @Test func aModeOnlyTheBoxChangedLands() {
        var world = PlanWorld(["a": .file("1"), "b": .file("1"), "c": .file("1"), "d": .folder(0o755)])
        for name in ["a", "b", "c"] { world.box[name]?.mode = 0o755 }
        // Its other name would get the mode too.
        world.project["b"]?.links = 2
        world.project["c"]?.mode = 0o600
        world.box["d"] = .folder(0o700)
        #expect(world.steps() == ["setMode a 755", "replaceFile b 755", "setFolderMode d 700"])
    }

    @Test func yourModeStaysWhenTheBoxOnlyWroteContent() {
        var world = PlanWorld(["a": .file("1")])
        world.box["a"] = .file("2", at: 1)
        world.project["a"]?.mode = 0o600
        #expect(world.steps() == ["replaceFile a 600"])
    }

    @Test func linksMustStayInside() {
        var world = PlanWorld(["a": .file("1"), "out": .link("/etc/hosts")])
        #expect(world.steps() == [])
        world.box["in"] = .link("a", at: 1)
        #expect(world.steps() == ["addLink in a"])
        world.box["bad"] = .link("../../etc", at: 1)
        world.box["out"] = .link("/etc/passwd", at: 1)
        #expect(world.refusals() == ["bad": .symlinkEscapesWorkspace, "out": .symlinkEscapesWorkspace])
    }

    @Test func namesThatDifferByCaseRefuseOnlyWhereTheyAreOneName() {
        var world = PlanWorld(["a": .file("1")])
        world.box["A"] = .file("2", at: 1)
        #expect(world.steps() == ["addFile A 644"])
        world.foldsCase = true
        #expect(world.refusals() == ["A": .caseCollision])
    }

    @Test func renamingByCaseAloneRefusesWhereTheyAreOneName() {
        var world = PlanWorld(["readme": .file("1")])
        world.box["readme"] = nil
        world.box["README"] = .file("1", at: 1)
        world.foldsCase = true
        #expect(world.refusals().values.allSatisfy { $0 == .caseCollision })
        #expect(world.refusals().isEmpty == false)
    }

    @Test func whatIsBehindSomethingElseNowRefuses() {
        var world = PlanWorld(["d": .folder(), "d/a": .file("1"), "d/b": .file("1")])
        world.box["d/a"] = .file("2", at: 1)
        world.box["d/b"] = nil
        world.outOfReach = ["d/a", "d/b"]
        #expect(world.refusals() == ["d/a": .changedInProject])
    }

    @Test func whatCanNotBeComparedRefuses() {
        var world = PlanWorld(["a": .file("1")])
        world.box["a"] = .file("2", at: 1)
        world.unreadable = ["a"]
        #expect(world.refusals() == ["a": .unreadable])
    }

    @Test func aStopIsNoPlan() {
        var world = PlanWorld(["a": .file("1")])
        world.box["a"] = .file("2", at: 1)
        world.stops = true
        #expect(world.plan() == .stopped)
    }

    @Test func aGitIndexOnlyLookedAtIsNoChangeOfYours() {
        var world = PlanWorld([".git/index": .index("a")])
        world.box[".git/index"] = .index("b", looks: 1)
        world.project[".git/index"] = .index("a", looks: 2)
        #expect(world.steps() == ["replaceFile .git/index 644"])
        world.box[".git/index"] = nil
        #expect(world.steps() == ["remove .git/index"])
    }

    @Test func aGitIndexTheBoxOnlyLookedAtStays() {
        var world = PlanWorld([".git/index": .index("a")])
        world.box[".git/index"] = .index("a", looks: 1)
        #expect(world.steps() == [])
        world.project[".git/index"] = .index("b", looks: 1)
        #expect(world.steps() == [])
        world.box[".git/index"]?.mode = 0o600
        world.project = world.opened
        #expect(world.steps() == ["replaceFile .git/index 600"])
    }

    @Test func aGitIndexBothStagedInRefuses() {
        var world = PlanWorld([".git/index": .index("a")])
        world.box[".git/index"] = .index("b", looks: 1)
        world.project[".git/index"] = .index("c", looks: 1)
        #expect(world.refusals() == [".git/index": .changedInProject])
        // One rv can't read is any other file.
        world.project[".git/index"]?.staged = nil
        #expect(world.refusals() == [".git/index": .changedInProject])
        var unread = PlanWorld([".git/index": .file("a")])
        unread.box[".git/index"] = .file("b", at: 1)
        unread.project[".git/index"] = .file("a ", at: 1)
        #expect(unread.refusals() == [".git/index": .changedInProject])
    }

    @Test func gitsNotesStayYoursWhereBothHaveThem() {
        var world = PlanWorld([".git/logs/HEAD": .file("1"), ".git/logs/refs/heads/main": .file("1")])
        world.box[".git/logs/HEAD"] = .file("box", at: 1)
        world.box[".git/logs/refs/heads/main"] = .file("box", at: 1)
        world.box[".git/ORIG_HEAD"] = .file("box", at: 1)
        world.project[".git/logs/HEAD"] = .file("mine", at: 1)
        world.project[".git/ORIG_HEAD"] = .file("mine", at: 1)
        #expect(world.steps() == ["replaceFile .git/logs/refs/heads/main 644"])
    }

    @Test func everythingThatGoesIsListedWithIt() {
        var world = PlanWorld(["d": .folder(), "d/a": .file("1"), "b": .file("1")])
        for name in ["d", "d/a", "b"] { world.box[name] = nil }
        guard case .steps(let plan) = world.plan() else {
            Issue.record("expected steps")
            return
        }
        #expect(Set(plan.removed.keys) == ["d", "d/a", "b"])
    }
}

/// Three trees in memory, and the planner run on them.
private struct PlanWorld {
    struct Item: Equatable {
        var kind: ProjectFileStamp.Kind
        /// The text of a file, or where a link points.
        var content = ""
        var mode: UInt32 = 0o644
        var written: Int64 = 0
        var changed: Int64 = 0
        var links: UInt64 = 1
        /// What a git index stages.
        var staged: String?

        static func index(_ staged: String, looks: Int64 = 0) -> Item {
            Item(kind: .file, content: "\(staged), looked \(looks) times", written: looks, changed: looks, staged: staged)
        }

        static func file(_ text: String, mode: UInt32 = 0o644, at time: Int64 = 0) -> Item {
            Item(kind: .file, content: text, mode: mode, written: time, changed: time)
        }

        static func folder(_ mode: UInt32 = 0o755) -> Item { Item(kind: .folder, mode: mode) }

        static func link(_ target: String, at time: Int64 = 0) -> Item {
            Item(kind: .link, content: target, mode: 0o777, written: time, changed: time)
        }

        func stamp(_ inode: UInt64, device: UInt64) -> ProjectFileStamp {
            ProjectFileStamp(
                kind: kind, device: device, inode: inode, links: links, mode: mode, size: Int64(content.utf8.count),
                written: .init(seconds: written, nanoseconds: 0), changed: .init(seconds: changed, nanoseconds: 0))
        }
    }

    let opened: [String: Item]
    var box: [String: Item]
    var project: [String: Item]
    var buildFolders: [String: Set<String>] = [:]
    var checkouts: Set<String> = []
    var outOfReach: Set<String> = []
    var unreadable: Set<String> = []
    var foldsCase = false
    var stops = false

    init(_ opened: [String: Item]) {
        self.opened = opened
        box = opened
        project = opened
    }

    private func inode(_ name: String) -> UInt64 { UInt64(name.utf8.reduce(7) { ($0 * 31 + Int($1)) % 1_000_003 }) }

    private func stamp(_ item: Item, _ name: String, device: UInt64) -> ProjectFileStamp {
        item.stamp(inode(name), device: device)
    }

    func plan() -> ProjectCopyPlanning {
        let baseline = Dictionary(uniqueKeysWithValues: opened.map { name, item in
            (name, ProjectBaseline(
                project: stamp(item, name, device: 1), copy: stamp(item, name, device: 2), staged: item.staged))
        })
        let tree = ProjectCopyTree(
            entries: Dictionary(uniqueKeysWithValues: box.map { ($0.key, stamp($0.value, $0.key, device: 2)) }),
            targets: box.filter { $0.value.kind == .link }.mapValues(\.content))
        let world = self
        return ProjectCopyPlanner.plan(baseline: baseline, box: tree, facts: ProjectCopyFacts(
            project: { name in
                if world.outOfReach.contains(name) { return .outOfReach }
                return world.project[name].map { .found(world.stamp($0, name, device: 1)) } ?? .missing
            },
            sameContent: { name in
                guard world.unreadable.contains(name) == false else { return nil }
                return world.box[name]?.content == world.project[name]?.content
            },
            staged: { name, side in (side == .project ? world.project : world.box)[name]?.staged },
            folder: { name in
                let held = world.project.keys.filter { $0.folderOfRelativePath == name }
                    .map { String($0.dropFirst(name.count + 1)) }
                let builds = world.buildFolders[name] ?? []
                return ProjectFolderNames(
                    names: held + builds, buildFolders: builds, isOtherCheckout: world.checkouts.contains(name))
            },
            foldsCase: { _ in world.foldsCase }, shouldStop: { world.stops }))
    }

    /// The steps in words; nil for anything but steps.
    func steps() -> [String]? {
        guard case .steps(let plan) = plan() else { return nil }
        return plan.steps.map { step in
            switch step {
            case .makeFolder(let name): "makeFolder \(name)"
            case .addFile(let name, let mode): "addFile \(name) \(String(mode, radix: 8))"
            case .addLink(let name, let target): "addLink \(name) \(target)"
            case .replaceFile(let name, let mode, _): "replaceFile \(name) \(String(mode, radix: 8))"
            case .replaceLink(let name, let target, _): "replaceLink \(name) \(target)"
            case .setMode(let name, let mode, _): "setMode \(name) \(String(mode, radix: 8))"
            case .remove(let name, _): "remove \(name)"
            case .removeFolder(let name, _): "removeFolder \(name)"
            case .setFolderMode(let name, let mode): "setFolderMode \(name) \(String(mode, radix: 8))"
            }
        }
    }

    func refusals() -> [String: WorkspacePublishRejection.Reason] {
        guard case .refused(let refused) = plan() else { return [:] }
        return Dictionary(refused.map { ($0.relative, $0.reason) }, uniquingKeysWith: { first, _ in first })
    }
}
