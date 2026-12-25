#if os(Linux)
import CRVLinux
import Foundation
import Glibc
import RVDomain
import RVTestLaws
import Synchronization
import Testing
@testable import RVIsolation

/// Landing a box's work in a project that stayed in use (Linux).
@Suite("Project copy publish")
struct ProjectCopyPublishTests {
    @Test func theBoxsWorkLandsBesideYours() throws {
        let fixture = try Self.seeded()
        let boundary = try fixture.open()
        try Self.edit(boundary.boxRoot)
        // Yours, meanwhile, in the project itself.
        try fixture.write("yours.txt", "yours\n")
        try fixture.write("keep/k.txt", "yours\n")
        #expect(succeeds(boundary.publishAndRestore()))
        #expect(boundary.publishOutcome == .committed(leftovers: []))
        #expect(fixture.text("a.txt") == "a2\n" && fixture.text("new/n.txt") == "n\n")
        #expect(fixture.text("yours.txt") == "yours\n" && fixture.text("keep/k.txt") == "yours\n")
        #expect(access(fixture.project + "/gone", F_OK) != 0)
        #expect(ProjectTree.linkTarget(fixture.project + "/l", in: AT_FDCWD) == "new/n.txt")
        #expect(Self.mode(fixture, "tool") == 0o755)
        #expect(fixture.rollbacks.isEmpty && fixture.copies.isEmpty && boundary.isReleased)
        // A second close has nothing left to do.
        #expect(succeeds(boundary.publishAndRestore()))
    }

    @Test func aFileBothSidesChangedStopsThePublishAndKeepsBoth() throws {
        let fixture = try Self.seeded()
        let boundary = try fixture.open()
        try Self.edit(boundary.boxRoot)
        try fixture.write("a.txt", "yours\n")
        let before = ProjectCopyFixture.state(fixture.project)
        #expect(succeeds(boundary.publishAndRestore()) == false)
        #expect(boundary.publishOutcome == .rejected([.init(relative: "a.txt", reason: .changedInProject)]))
        #expect(ProjectCopyFixture.state(fixture.project) == before)
        let kept = try #require(boundary.retainedRejectedImagePath)
        #expect((kept as NSString).lastPathComponent.hasPrefix("kept-") && boundary.isReleased)
        #expect(ProjectCopyFixture.text(kept + "/a.txt") == "a2\n")
        #expect(ProjectCopyFixture.text(kept + "/new/n.txt") == "n\n")
        // Nothing done to the closed box reaches the kept work, or says it landed.
        #expect(succeeds(boundary.publishAndRestore()) == false)
        #expect(succeeds(boundary.discardAndRestore()))
        #expect(ProjectCopyFixture.text(kept + "/a.txt") == "a2\n")
    }

    /// Even when the project is as the box found it: such a program could
    /// change the copy while rv lands it.
    @Test func aProgramOfTheBoxThatMayBeLeftStopsThePublish() throws {
        let fixture = try Self.seeded()
        let boundary = try fixture.open()
        try Self.edit(boundary.boxRoot)
        let before = ProjectCopyFixture.state(fixture.project)
        boundary.programsMayBeLeft()
        #expect(succeeds(boundary.publishAndRestore()) == false)
        #expect(boundary.publishOutcome == .rejected([.init(relative: "the box's copy", reason: .programsLeft)]))
        #expect(ProjectCopyFixture.state(fixture.project) == before)
        let kept = try #require(boundary.retainedRejectedImagePath)
        #expect(ProjectCopyFixture.text(kept + "/a.txt") == "a2\n" && boundary.isReleased)
    }

    @Test(arguments: [true, false]) func aFilesOtherNamesKeepTheirContent(inPlace: Bool) throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("dep", "store")
        // One name from before the box opened, one planted while it was open.
        try #require(link(fixture.project + "/dep", fixture.outside) == 0)
        let boundary = try fixture.open()
        try #require(link(fixture.project + "/dep", fixture.outside + "-planted") == 0)
        try ProjectCopyFixture.write(boundary.boxRoot + "/dep", "box", inPlace: inPlace)
        #expect(succeeds(boundary.publishAndRestore()))
        #expect(fixture.text("dep") == "box")
        #expect(ProjectCopyFixture.text(fixture.outside) == "store")
        #expect(ProjectCopyFixture.text(fixture.outside + "-planted") == "store")
        for path in [fixture.outside, fixture.outside + "-planted"] { unlink(path) }
    }

    @Test func aModeDoesNotReachAnotherName() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("dep", "store")
        try #require(link(fixture.project + "/dep", fixture.outside) == 0)
        let boundary = try fixture.open()
        try #require(chmod(boundary.boxRoot + "/dep", 0o755) == 0)
        #expect(succeeds(boundary.publishAndRestore()))
        #expect(Self.mode(fixture, "dep") == 0o755 && Self.mode(fixture, "../outside") == 0o644)
        unlink(fixture.outside)
    }

    @Test func aLinkPutWhereAFolderWasIsNotFollowed() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("d/a", "one")
        try ProjectCopyFixture.write(fixture.outside + "/a", "one")
        let boundary = try fixture.open()
        try ProjectCopyFixture.write(boundary.boxRoot + "/d/a", "box")
        try #require(rename(fixture.project + "/d", fixture.project + "/moved") == 0)
        try #require(symlink("../outside", fixture.project + "/d") == 0)
        #expect(succeeds(boundary.publishAndRestore()) == false)
        #expect(boundary.publishOutcome == .rejected([.init(relative: "d/a", reason: .changedInProject)]))
        #expect(ProjectCopyFixture.text(fixture.outside + "/a") == "one" && fixture.text("moved/a") == "one")
    }

    @Test func aProjectThatMovedAwayGetsNothing() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("a", "one")
        let boundary = try fixture.open()
        try ProjectCopyFixture.write(boundary.boxRoot + "/a", "box")
        try #require(rename(fixture.project, fixture.outside) == 0)
        try FileManager.default.createDirectory(atPath: fixture.project, withIntermediateDirectories: true)
        try fixture.write("a", "one")
        #expect(succeeds(boundary.publishAndRestore()) == false)
        #expect(boundary.publishOutcome == .rejected([.init(relative: fixture.project, reason: .projectMoved)]))
        #expect(fixture.text("a") == "one" && ProjectCopyFixture.text(fixture.outside + "/a") == "one")
    }

    @Test func aReplacedFileKeepsItsAttributes() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("a", "one", mode: 0o640)
        let file = Glibc.open(fixture.project + "/a", O_RDWR)
        try #require(file >= 0)
        defer { close(file) }
        guard writeXattr(file, "user.note", Array("yours".utf8)) else {
            try Test.cancel("this file system has no user attributes")
        }
        let boundary = try fixture.open()
        try ProjectCopyFixture.write(boundary.boxRoot + "/a", "two")
        #expect(succeeds(boundary.publishAndRestore()))
        let now = Glibc.open(fixture.project + "/a", O_RDONLY)
        defer { close(now) }
        #expect(readXattr(now, "user.note") == Array("yours".utf8))
        #expect(fixture.text("a") == "two" && Self.mode(fixture, "a") == 0o640)
    }

    /// `chattr +F`, which ext4 made with `-O casefold` takes on an empty folder.
    @Test func namesThatDifferByCaseAreRefusedWhereTheFolderTakesThemForOne() throws {
        let fixture = try ProjectCopyFixture()
        let folder = Glibc.open(fixture.project, O_RDONLY | O_DIRECTORY)
        try #require(folder >= 0)
        defer { close(folder) }
        guard Self.foldCase(fixture.project), rv_linux_folds_case(folder) == 1 else {
            #expect(rv_linux_folds_case(folder) != 1)
            try fixture.write("readme", "one")
            let boundary = try fixture.open()
            try ProjectCopyFixture.write(boundary.boxRoot + "/README", "box")
            // Where the file system does not say, it is taken to fold.
            #expect(succeeds(boundary.publishAndRestore()) == (rv_linux_folds_case(folder) == 0))
            return
        }
        try fixture.write("readme", "one")
        #expect(fixture.text("README") == "one")
        let boundary = try fixture.open()
        try ProjectCopyFixture.write(boundary.boxRoot + "/README", "box")
        #expect(succeeds(boundary.publishAndRestore()) == false)
        guard case .rejected(let refusals) = boundary.publishOutcome else {
            Issue.record("\(boundary.publishOutcome)")
            return
        }
        #expect(refusals.map(\.relative) == ["README"])
        #expect(fixture.text("readme") == "one")
    }

    @Test func aPipeTheBoxMadeIsRefusedByName() throws {
        let fixture = try Self.seeded()
        let boundary = try fixture.open()
        try Self.edit(boundary.boxRoot)
        try #require(mkfifo(boundary.boxRoot + "/keep/pipe", 0o600) == 0)
        let before = ProjectCopyFixture.state(fixture.project)
        #expect(succeeds(boundary.publishAndRestore()) == false)
        #expect(boundary.publishOutcome == .rejected([.init(relative: "keep/pipe", reason: .unsupportedFileType)]))
        #expect(ProjectCopyFixture.state(fixture.project) == before)
    }

    @Test func aFailureAtAnyStepPutsEverythingBack() throws {
        for swaps in [true, false] {
            for index in 0..<Self.editSteps {
                let fixture = try Self.seeded()
                let boundary = try fixture.open()
                try Self.edit(boundary.boxRoot)
                let before = ProjectCopyFixture.state(fixture.project)
                let outcome = try WorkspacePublishFaults.$commitFault.withValue({ step, _ in step == index }) {
                    try Self.publish(fixture, from: boundary, swaps: swaps)
                }
                guard case .rolledBack = outcome else {
                    Issue.record("step \(index), swaps \(swaps): \(outcome)")
                    return
                }
                #expect(ProjectCopyFixture.state(fixture.project) == before, "step \(index), swaps \(swaps)")
                #expect(fixture.rollbacks.isEmpty)
                _ = boundary.discardAndRestore()
            }
        }
    }

    @Test func aFileSystemThatSwapsNoNamesGetsTheSame() throws {
        let fixture = try Self.seeded()
        let boundary = try fixture.open()
        defer { _ = boundary.discardAndRestore() }
        try Self.edit(boundary.boxRoot)
        let steps = Mutex(0)
        let outcome = try WorkspacePublishFaults.$commitFault.withValue({ step, _ in
            steps.withLock { $0 = step + 1 }
            return false
        }) { try Self.publish(fixture, from: boundary, swaps: false) }
        #expect(outcome == .committed(leftovers: []))
        // `aFailureAtAnyStep…` fails each of them.
        #expect(steps.withLock { $0 } == Self.editSteps)
        #expect(fixture.text("a.txt") == "a2\n" && fixture.text("new/n.txt") == "n\n" && fixture.rollbacks.isEmpty)
        #expect(access(fixture.project + "/gone", F_OK) != 0)
    }

    @Test func whatYouWriteWhileItLandsIsNotLost() throws {
        for swaps in [true, false] {
            let fixture = try Self.seeded()
            let boundary = try fixture.open()
            defer { _ = boundary.discardAndRestore() }
            try Self.edit(boundary.boxRoot)
            let project = fixture.project
            // Compared already, and not yet replaced.
            let outcome = try WorkspacePublishFaults.$commitFault.withValue({ _, name in
                if name == "a.txt" { try? ProjectCopyFixture.write(project + "/a.txt", "yours, just now\n") }
                return false
            }) { try Self.publish(fixture, from: boundary, swaps: swaps) }
            #expect(outcome == .rolledBack(failedAt: "a.txt"))
            #expect(fixture.text("a.txt") == "yours, just now\n" && fixture.rollbacks.isEmpty)
            #expect(fixture.text("gone/g.txt") == "g\n" && access(project + "/new", F_OK) != 0)
        }
    }

    @Test func whatYouAddToAFolderAsItGoesKeepsIt() throws {
        let fixture = try Self.seeded()
        let boundary = try fixture.open()
        defer { _ = boundary.discardAndRestore() }
        try Self.edit(boundary.boxRoot)
        let project = fixture.project
        let outcome = try WorkspacePublishFaults.$commitFault.withValue({ _, name in
            if name == "gone" { try? ProjectCopyFixture.write(project + "/gone/yours", "yours\n") }
            return false
        }) { try Self.publish(fixture, from: boundary, swaps: true) }
        #expect(outcome == .rolledBack(failedAt: "gone"))
        #expect(fixture.text("gone/yours") == "yours\n" && fixture.text("gone/g.txt") == "g\n")
        #expect(fixture.text("a.txt") == "a\n")
    }

    @Test func aStoppedPublishChangesNothingAndKeepsTheCopy() async throws {
        let fixture = try Self.seeded()
        let boundary = try fixture.open()
        try Self.edit(boundary.boxRoot)
        let before = ProjectCopyFixture.state(fixture.project)
        let landed = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return succeeds(boundary.publishAndRestore())
        }.value
        #expect(landed == false && boundary.publishOutcome == .notRun)
        #expect(ProjectCopyFixture.state(fixture.project) == before)
        let kept = try #require(boundary.retainedRejectedImagePath)
        #expect(ProjectCopyFixture.text(kept + "/a.txt") == "a2\n")
    }

    // MARK: Masked keys

    private static let key = "sk-ant-" + String(repeating: "x7Kq", count: 10)

    @Test func yourKeyStaysYoursWhateverChangesAroundIt() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write(".env", "ANTHROPIC_API_KEY=\(Self.key)\nA=1\n")
        try fixture.write("sub/.env", "ANTHROPIC_API_KEY=\(Self.key)\nA=1\n")
        let boundary = try fixture.open()
        #expect(try boundary.maskSecrets(mint: BoxMaskMint.standard).get().swaps.count == 2)
        let masked = try #require(ProjectCopyFixture.text(boundary.boxRoot + "/.env"))
        #expect(masked.contains(Self.key) == false)
        // The box writes in one; you write in the other.
        try ProjectCopyFixture.write(boundary.boxRoot + "/.env", masked + "B=2\n")
        try fixture.write("sub/.env", "ANTHROPIC_API_KEY=\(Self.key)\nA=1\nMINE=3\n")
        #expect(succeeds(boundary.publishAndRestore()))
        #expect(fixture.text(".env") == "ANTHROPIC_API_KEY=\(Self.key)\nA=1\nB=2\n")
        #expect(fixture.text("sub/.env") == "ANTHROPIC_API_KEY=\(Self.key)\nA=1\nMINE=3\n")
    }

    // MARK: Any edits at all

    /// Random edits on both sides, on real folders: what lands is the box's
    /// change of what you left alone, and nothing of yours is ever lost.
    @Test(arguments: 1...60) func nothingOfYoursIsEverLost(seed: UInt64) throws {
        var random = SplitMix64(seed: seed)
        let fixture = try ProjectCopyFixture()
        let names = ["a", "b", "d/a", "d/b", "d/e/a", "f/a", "f/b", "g"]
        for name in names where Bool.random(using: &random) { try fixture.write(name, "start \(name)") }
        if random.next() % 3 == 0 { try? FileManager.default.createDirectory(atPath: fixture.project + "/f/empty", withIntermediateDirectories: true) }
        let start = Self.files(fixture.project)
        let boundary = try fixture.open()
        try Self.shake(boundary.boxRoot, names: names, word: "box", &random)
        try Self.shake(fixture.project, names: names, word: "yours", &random)
        let box = Self.files(boundary.boxRoot)
        let yours = Self.files(fixture.project)
        let landed = succeeds(boundary.publishAndRestore())
        let now = Self.files(fixture.project)
        #expect(fixture.rollbacks.isEmpty)
        guard landed else {
            #expect(now == yours)
            let kept = try #require(boundary.retainedRejectedImagePath)
            #expect(Self.files(kept) == box)
            // Refused only for a name that both sides changed, or one that
            // is a file on one side and a folder on the other.
            guard case .rejected(let refusals) = boundary.publishOutcome else {
                Issue.record("seed \(seed): \(boundary.publishOutcome)")
                return
            }
            for refusal in refusals { #expect([.changedInProject, .kindChanged].contains(refusal.reason)) }
            return
        }
        for name in Set(start.keys).union(box.keys).union(yours.keys) {
            let expected: String?? = switch (box[name] == start[name], yours[name] == start[name]) {
            case (true, _): .some(yours[name])
            case (false, true): .some(box[name])
            // Both changed it: the same way, or one removed what the other
            // wrote. Then the written one is there.
            case (false, false): .some(box[name] ?? yours[name])
            }
            #expect(now[name] == expected, "seed \(seed), \(name)")
        }
    }

    // MARK: What the tests share

    static func seeded() throws -> ProjectCopyFixture {
        let fixture = try ProjectCopyFixture()
        try fixture.write("a.txt", "a\n")
        try fixture.write("tool", "t\n")
        try fixture.write("keep/k.txt", "k\n")
        try fixture.write("gone/g.txt", "g\n")
        try fixture.write("gone/h/i.txt", "i\n")
        try fixture.write("old.txt", "old\n")
        try #require(symlink("a.txt", fixture.project + "/l") == 0)
        return fixture
    }

    /// One of every step a publish has: `editSteps` in all.
    static func edit(_ box: String) throws {
        try ProjectCopyFixture.write(box + "/a.txt", "a2\n")
        try #require(chmod(box + "/tool", 0o755) == 0)
        try ProjectCopyFixture.write(box + "/new/n.txt", "n\n")
        try #require(symlink("n.txt", box + "/new/l") == 0)
        try #require(unlink(box + "/l") == 0 && symlink("new/n.txt", box + "/l") == 0)
        try #require(chmod(box + "/keep", 0o700) == 0)
        try #require(unlink(box + "/old.txt") == 0)
        try FileManager.default.removeItem(atPath: box + "/gone")
    }

    /// new, new/n.txt, new/l, a.txt, l, tool, old.txt, gone, and the modes
    /// of new and keep.
    static let editSteps = 10

    static func publish(
        _ fixture: ProjectCopyFixture, from boundary: ProjectCopyBoundary, swaps: Bool
    ) throws -> WorkspacePublishOutcome {
        let held = boundary.heldDescriptors()
        try #require(held.count == 3)
        let device = try #require(ProjectTree.info(held[0])).st_dev
        return ProjectCopyPublish(
            look: ProjectCopyLook(
                project: LiveProject(folder: held[0], device: UInt64(device)), box: held[1]),
            baseline: boundary.baseline, rollback: ProjectTree.rollbackPrefix + "test", swaps: swaps
        ).run()
    }

    static func foldCase(_ folder: String) -> Bool {
        let chattr = Process()
        chattr.executableURL = URL(fileURLWithPath: "/usr/bin/chattr")
        chattr.arguments = ["+F", folder]
        chattr.standardError = FileHandle.nullDevice
        guard (try? chattr.run()) != nil else { return false }
        chattr.waitUntilExit()
        return chattr.terminationStatus == 0
    }

    static func mode(_ fixture: ProjectCopyFixture, _ relative: String) -> mode_t? {
        var info = stat()
        return lstat(fixture.project + "/" + relative, &info) == 0 ? info.st_mode & 0o777 : nil
    }

    /// The files under `root` with their text; folders don't count.
    static func files(_ root: String) -> [String: String] {
        var files: [String: String] = [:]
        for name in (try? FileManager.default.subpathsOfDirectory(atPath: root)) ?? [] {
            var info = stat()
            guard lstat(root + "/" + name, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            files[name] = ProjectCopyFixture.text(root + "/" + name)
        }
        return files
    }

    /// A few writes, removals, renames and whole folders gone.
    static func shake(_ root: String, names: [String], word: String, _ random: inout SplitMix64) throws {
        for _ in 0..<Int.random(in: 0...4, using: &random) {
            let name = names.randomElement(using: &random) ?? "a"
            let path = root + "/" + name
            switch Int.random(in: 0..<7, using: &random) {
            case 0, 1: try? ProjectCopyFixture.write(path, "\(word) \(name) \(random.next() % 3)")
            case 2: try? ProjectCopyFixture.write(path, "both", inPlace: false)
            case 3: unlink(path)
            case 4: rename(path, root + "/" + (names.randomElement(using: &random) ?? "b"))
            case 5: try? FileManager.default.removeItem(atPath: root + "/d")
            default: try? ProjectCopyFixture.write(root + "/new/\(name)", "\(word) new")
            }
        }
    }
}

#endif
