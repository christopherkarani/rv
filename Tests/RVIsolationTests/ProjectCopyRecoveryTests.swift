#if os(Linux)
import Foundation
import Glibc
import RVDomain
import RVTestLaws
import Synchronization
import Testing
@testable import RVIsolation
@testable import RVIsolationCore

/// What is left of a box whose host died (Linux). A landing is cut on a
/// thread that never gets any further, so the disk is as a crash leaves it.
@Suite("Recovering a private copy")
struct ProjectCopyRecoveryTests {
    typealias Moment = WorkspacePublishFaults.Moment

    // MARK: A landing that was cut short

    /// Before the first step, before each of the others, between the two
    /// halves of a replacement, and after the last.
    @Test(arguments: [true, false]) func aLandingCutShortIsTakenBack(swaps: Bool) throws {
        let steps = (0..<ProjectCopyPublishTests.editSteps).map(Cut.step)
        let halves: [Cut] = swaps ? [] : [.moment(.taken("a.txt")), .moment(.taken("l"))]
        for cut in [.moment(.staged), .moment(.recorded)] + steps + halves + [.moment(.stepped)] {
            let box = try DeadBox { try ProjectCopyPublishTests.edit($0) }
            let work = ProjectCopyFixture.state(box.copy)
            let before = ProjectCopyFixture.state(box.fixture.project)
            #expect(try box.land(swaps: swaps, until: cut), "\(cut)")
            #expect(box.fixture.rollbacks.count == 1)
            #expect(box.recover() == .recovered(box.id), "\(cut)")
            #expect(ProjectCopyFixture.state(box.fixture.project) == before, "\(cut)")
            #expect(ProjectCopyFixture.state(box.kept) == work, "\(cut)")
            box.expectNothingElseLeft(copies: [box.keptName])
        }
    }

    /// Its last step is done and its record gone, or rv only had to say so.
    @Test func aLandingThatWasDoneStays() throws {
        for cut in [Cut.moment(.forgotten), .end] {
            let box = try DeadBox { try ProjectCopyPublishTests.edit($0) }
            let work = ProjectCopyPublishTests.files(box.copy)
            try box.land(swaps: true, until: cut)
            let landed = ProjectCopyFixture.state(box.fixture.project)
                .filter { $0.key.hasPrefix(ProjectTree.rollbackPrefix) == false }
            #expect(box.recover() == .recovered(box.id))
            #expect(ProjectCopyFixture.state(box.fixture.project) == landed, "\(cut)")
            #expect(ProjectCopyPublishTests.files(box.fixture.project) == work, "\(cut)")
            box.expectNothingElseLeft(copies: [])
        }
    }

    @Test(arguments: [true, false]) func takingItBackCanBeCutShortToo(swaps: Bool) throws {
        for name in ["keep", "new", "gone", "old.txt", "tool", "l", "a.txt", "new/l", "new/n.txt"] {
            let box = try DeadBox { try ProjectCopyPublishTests.edit($0) }
            let before = ProjectCopyFixture.state(box.fixture.project)
            try box.land(swaps: swaps, until: .moment(.stepped))
            let settlement = try box.settlement()
            #expect(try park(at: .moment(.undoing(name))) {
                _ = settlement.takeBackLanding(leavingChanged: false)
            })
            #expect(box.recover() == .recovered(box.id), "\(name)")
            #expect(ProjectCopyFixture.state(box.fixture.project) == before, "\(name)")
            box.expectNothingElseLeft(copies: [box.keptName])
        }
    }

    // MARK: And you went on working

    @Test(arguments: [true, false]) func whatYouChangedSinceIsNotTakenBack(inPlace: Bool) throws {
        let box = try DeadBox { try ProjectCopyPublishTests.edit($0) }
        let fixture = box.fixture
        try box.land(swaps: true, until: .moment(.stepped))
        try ProjectCopyFixture.write(fixture.project + "/a.txt", "a2\nand yours\n", inPlace: inPlace)
        try fixture.write("new/yours", "yours\n")
        let after = ProjectCopyFixture.state(fixture.project)
        let block = WorkspaceRecoveryBlock(workspace: box.id, reason: .publicationConflict)
        #expect(box.recover() == .blocked(block))
        #expect(ProjectCopyFixture.state(fixture.project) == after)
        #expect(WorkspaceRecovery.assess(try box.directory(), lifecycleLog: box.log) == .blocked(block))

        guard case .abandoned(let report) = WorkspaceRecovery.abandon(
            try box.directory(), lifecycleLog: box.log, runtimeLog: box.runtimeLog)
        else {
            Issue.record("the box could not be given up")
            return
        }
        #expect(fixture.text("a.txt") == "a2\nand yours\n" && fixture.text("new/yours") == "yours\n")
        #expect(fixture.text("gone/g.txt") == "g\n" && fixture.text("old.txt") == "old\n")
        #expect(access(fixture.project + "/new/n.txt", F_OK) != 0)
        #expect(ProjectTree.linkTarget(fixture.project + "/l", in: AT_FDCWD) == "a.txt")
        let earlier = try #require(report.earlierVersions)
        #expect(ProjectCopyPublishTests.files(earlier) == ["kept/a.txt": "a\n"])
        #expect(report.retainedImage == box.kept && report.volumePresent)
        #expect(report.discarded.contains("a.txt") && report.discardedCount == report.discarded.count)
        #expect(box.recover() == .clean)
    }

    /// What was set aside is not taken for what a landing leaves behind.
    @Test func earlierVersionsOutliveTheNextCrash() throws {
        let box = try DeadBox { try ProjectCopyPublishTests.edit($0) }
        try box.land(swaps: true, until: .moment(.stepped))
        try box.fixture.write("a.txt", "yours\n")
        let settlement = try box.settlement()
        #expect(try park(at: .moment(.forgotten)) { _ = settlement.takeBackLanding(leavingChanged: true) })
        #expect(box.recover() == .recovered(box.id))
        let rollback = try #require(box.fixture.rollbacks.first)
        #expect(ProjectCopyPublishTests.files(box.fixture.project + "/" + rollback) == ["kept/a.txt": "a\n"])
        #expect(box.fixture.text("a.txt") == "yours\n" && box.fixture.text("old.txt") == "old\n")
    }

    /// Only names the landing had reached count.
    @Test func whatItHadNotReachedIsYoursToChange() throws {
        let box = try DeadBox { try ProjectCopyPublishTests.edit($0) }
        try box.land(swaps: true, until: .before("a.txt"))
        try box.fixture.write("a.txt", "yours\n")
        try box.fixture.write("old.txt", "yours too\n")
        #expect(box.recover() == .recovered(box.id))
        #expect(box.fixture.text("a.txt") == "yours\n" && box.fixture.text("old.txt") == "yours too\n")
        #expect(access(box.fixture.project + "/new", F_OK) != 0)
        box.expectNothingElseLeft(copies: [box.keptName])
    }

    /// Cut anywhere, with any edits of yours after it: whatever you wrote is
    /// in the project at the end, and whatever the landing took is there or
    /// in the folder rv names.
    @Test(arguments: 1...60) func nothingOfYoursIsLostWhateverYouDoAfter(seed: UInt64) throws {
        var random = SplitMix64(seed: seed)
        let names = ["a", "b", "d/a", "d/b", "d/e/a", "f/a", "f/b", "g"]
        let box = try DeadBox(seed: { fixture in
            for name in names { try fixture.write(name, "start \(name)") }
        }, edit: { try ProjectCopyPublishTests.shake($0, names: names, word: "box", &random) })
        let start = ProjectCopyPublishTests.files(box.fixture.project)
        let wasCut = try box.land(
            swaps: Bool.random(using: &random), until: .step(Int.random(in: 0..<5, using: &random)))
        let cut = ProjectCopyPublishTests.files(box.fixture.project)
        try ProjectCopyPublishTests.shake(box.fixture.project, names: names, word: "yours", &random)
        func mine(_ files: [String: String]) -> [String: String] {
            files.filter { $0.key.hasPrefix(ProjectTree.rollbackPrefix) == false }
        }
        let yours = mine(ProjectCopyPublishTests.files(box.fixture.project))
        var earlier: [String: String] = [:]
        switch box.recover() {
        case .recovered:
            break
        case .blocked(let block):
            #expect(block.reason == .publicationConflict)
            #expect(mine(ProjectCopyPublishTests.files(box.fixture.project)) == yours, "seed \(seed)")
            guard case .abandoned(let report) = WorkspaceRecovery.abandon(
                try box.directory(), lifecycleLog: box.log, runtimeLog: box.runtimeLog)
            else {
                Issue.record("seed \(seed): the box could not be given up")
                return
            }
            earlier = report.earlierVersions.map(ProjectCopyPublishTests.files) ?? [:]
        case let other:
            Issue.record("seed \(seed): \(other)")
        }
        let now = mine(ProjectCopyPublishTests.files(box.fixture.project))
        for (name, text) in yours where text.hasPrefix("yours") || text == "both" && cut[name] != text {
            #expect(now[name] == text, "seed \(seed), \(name)")
        }
        // What the project had at the start is under its name, unless you
        // had it otherwise, or where rv said.
        for (name, text) in start where wasCut && now[name] != text {
            #expect(
                earlier["kept/" + name] == text || yours[name] != cut[name],
                "seed \(seed), \(name): \([cut, yours, now].map { $0[name] ?? "none" }), \(earlier)")
        }
        #expect(box.recover() == .clean)
    }

    @Test func theOwnerIsToldOnceAndPlainly() {
        #expect(WorkspaceRecovery.notice(.none, .gone) == nil)
        #expect(WorkspaceRecovery.notice(.none, .kept("/c/kept-1"))
            == "rv closed a box that was cut off. The box's changes are kept in /c/kept-1.")
        #expect(WorkspaceRecovery.notice(.takenBack(earlier: "/p/.rv-rollback-1"), .kept("/c/kept-1"))
            == "rv closed a box that was cut off while it landed its work, and put your project back as it was"
            + " before that. You have changed some of those files since, so they stay as they are. Their earlier"
            + " versions are in /p/.rv-rollback-1. The box's changes are kept in /c/kept-1.")
    }

    // MARK: The copy

    @Test func aBoxThatChangedNothingLeavesNothing() throws {
        let key = "sk-ant-" + String(repeating: "x7Kq", count: 10)
        let box = try DeadBox(seed: { try $0.write(".env", "ANTHROPIC_API_KEY=\(key)\n") }, edit: { _ in })
        let before = ProjectCopyFixture.state(box.fixture.project)
        #expect(box.recover() == .recovered(box.id))
        #expect(ProjectCopyFixture.state(box.fixture.project) == before)
        box.expectNothingElseLeft(copies: [])
    }

    @Test func workThatNeverLandedIsKeptWithoutYourKeys() throws {
        let key = "sk-ant-" + String(repeating: "x7Kq", count: 10)
        let box = try DeadBox(
            seed: { try $0.write(".env", "ANTHROPIC_API_KEY=\(key)\n") }, edit: { try ProjectCopyFixture.write($0 + "/b", "box") })
        #expect(box.recover() == .recovered(box.id))
        #expect(ProjectCopyFixture.text(box.kept + "/b") == "box")
        #expect(ProjectCopyFixture.text(box.kept + "/.env")?.contains(key) == false)
        #expect(access(box.fixture.project + "/b", F_OK) != 0)
        box.expectNothingElseLeft(copies: [box.keptName])
        // Said once more when rv stopped before it could say so in its log.
        #expect(try box.settlement().settleCopy(unlanded: nil) == .kept(box.kept))
    }

    @Test func aCopyThatIsGoneStopsNothing() throws {
        let box = try DeadBox { try ProjectCopyFixture.write($0 + "/b", "box") }
        try FileManager.default.removeItem(atPath: box.copy)
        #expect(box.recover() == .recovered(box.id))
        box.expectNothingElseLeft(copies: [])
    }

    /// Someone's folder under the copy's name is not the copy.
    @Test func anotherFolderInItsPlaceIsLeftAlone() throws {
        let box = try DeadBox { try ProjectCopyFixture.write($0 + "/b", "box") }
        try #require(rename(box.copy, box.copy + "-mine") == 0)
        try ProjectCopyFixture.write(box.copy + "/other", "other")
        #expect(box.recover() == .recovered(box.id))
        #expect(ProjectCopyFixture.text(box.copy + "/other") == "other")
        #expect(ProjectCopyFixture.text(box.copy + "-mine/b") == "box")
    }

    @Test func aSnapshotThatIsGoneKeepsTheCopy() throws {
        let box = try DeadBox { _ in }
        try #require(unlink(box.snapshot.path) == 0)
        #expect(box.recover() == .recovered(box.id))
        #expect(box.fixture.copies == [box.keptName])
    }

    @Test(arguments: ["/tmp/rv-elsewhere", "/copy-abc", "/tmp/copy-../x"])
    func aLogThatNamesAnotherFolderIsNotBelieved(path: String) throws {
        let box = try DeadBox { try ProjectCopyFixture.write($0 + "/b", "box") }
        let real = box.copy
        try box.rewriteLog { object in
            object["protectedPath"] = path
            var identity = object["identity"] as? [String: Any] ?? [:]
            var copy = identity["copy"] as? [String: Any] ?? [:]
            copy["path"] = path
            identity["copy"] = copy
            object["identity"] = identity
        }
        #expect(box.recover() == .blocked(WorkspaceRecoveryBlock(workspace: box.id, reason: .ambiguousSavedTree)))
        #expect(ProjectCopyFixture.text(real + "/b") == "box")
    }

    /// The same disk after a restart, under another number.
    @Test func aDiskMayHaveAnotherNumberTheNextTime() throws {
        let box = try DeadBox { try ProjectCopyPublishTests.edit($0) }
        let before = ProjectCopyFixture.state(box.fixture.project)
        try box.land(swaps: true, until: .moment(.stepped))
        try box.rewriteLog { object in
            var identity = object["identity"] as? [String: Any] ?? [:]
            for name in ["savedDevice", "lockDevice", "snapshotDevice", "volumeDevice"] { identity[name] = 7 }
            var copy = identity["copy"] as? [String: Any] ?? [:]
            copy["device"] = 7
            identity["copy"] = copy
            object["identity"] = identity
        }
        let rollback = try #require(box.fixture.rollbacks.first)
        for file in [box.snapshot.path, box.fixture.project + "/" + rollback + "/steps.json"] {
            try Self.renumber(file)
        }
        #expect(box.recover() == .recovered(box.id))
        #expect(ProjectCopyFixture.state(box.fixture.project) == before)
        #expect(box.fixture.copies == [box.keptName])
    }

    /// A stamp's second number is its device.
    private static func renumber(_ path: String) throws {
        let text = try #require(ProjectCopyFixture.text(path))
        let device = try #require(ProjectTree.info((path as NSString).deletingLastPathComponent, in: AT_FDCWD)).st_dev
        let changed = text.replacingOccurrences(of: #"\[([0-2]),\#(device),"#, with: "[$1,7,", options: .regularExpression)
        #expect(changed != text || path.hasSuffix(".json"))
        try ProjectCopyFixture.write(path, changed)
    }

    // MARK: The record

    @Test func aRecordRvCannotReadStopsIt() throws {
        let box = try DeadBox { try ProjectCopyPublishTests.edit($0) }
        try box.land(swaps: true, until: .moment(.stepped))
        let rollback = try #require(box.fixture.rollbacks.first)
        try ProjectCopyFixture.write(box.fixture.project + "/" + rollback + "/steps.json", "{\"steps\":[")
        let after = ProjectCopyFixture.state(box.fixture.project)
        #expect(box.recover() == .blocked(WorkspaceRecoveryBlock(workspace: box.id, reason: .publicationConflict)))
        guard case .abandoned(let report) = WorkspaceRecovery.abandon(
            try box.directory(), lifecycleLog: box.log, runtimeLog: box.runtimeLog)
        else {
            Issue.record("the box could not be given up")
            return
        }
        #expect(report.earlierVersions == box.fixture.project + "/" + rollback)
        #expect(ProjectCopyFixture.state(box.fixture.project) == after)
    }

    @Test(arguments: ["../x", "/x", "a//b", "", "a/../../x", ".", "a/."])
    func aRecordNamesOnlyWhatIsInTheProject(name: String) throws {
        let whole = try #require(ProjectLandingRecord(steps: [.take("a/b"), .take("x")]).data)
        #expect(ProjectLandingRecord(whole)?.steps.count == 2)
        #expect(ProjectLandingRecord(try #require(ProjectLandingRecord(steps: [.take("x"), .take(name)]).data)) == nil)
    }

    /// A folder of the landing's name can only be another's.
    @Test func aRollbackFolderThatIsThereIsNotReused() throws {
        let fixture = try ProjectCopyPublishTests.seeded()
        let boundary = try fixture.open()
        defer { _ = boundary.discardAndRestore() }
        try ProjectCopyPublishTests.edit(boundary.boxRoot)
        try fixture.write(".rv-rollback-test/old/a.txt", "yours\n")
        let before = ProjectCopyFixture.state(fixture.project)
        let outcome = try ProjectCopyPublishTests.publish(fixture, from: boundary, swaps: true)
        #expect(outcome == .rejected([.init(relative: ".rv-rollback-test", reason: .unreadable)]))
        #expect(ProjectCopyFixture.state(fixture.project) == before)
    }
}

// MARK: -

/// Where a landing ends for good.
private enum Cut: Equatable, Sendable {
    /// Before a step.
    case step(Int)
    case before(String)
    case moment(WorkspacePublishFaults.Moment)
    /// Nowhere.
    case end
}

/// Runs `body` on a thread that stops for ever at `cut`. False when the body
/// ended without getting there.
@discardableResult
private func park(at cut: Cut, _ body: @escaping @Sendable () -> Void) throws -> Bool {
    let stopped = DispatchSemaphore(value: 0)
    let wasCut = Mutex(false)
    let stop: @Sendable () -> Void = {
        wasCut.withLock { $0 = true }
        stopped.signal()
        while true { pause() }
    }
    Thread.detachNewThread {
        WorkspacePublishFaults.$reached.withValue({ if cut == .moment($0) { stop() } }) {
            WorkspacePublishFaults.$commitFault.withValue({ index, name in
                if cut == .step(index) || cut == .before(name) { stop() }
                return false
            }, operation: body)
        }
        stopped.signal()
    }
    try #require(stopped.wait(timeout: .now() + 60) == .success)
    return wasCut.withLock { $0 }
}

/// A workspace whose host is gone: its log, its snapshot and its copy.
private struct DeadBox {
    let fixture: ProjectCopyFixture
    let id: UUID
    let copy: String

    init(
        seed: (ProjectCopyFixture) throws -> Void = { _ in }, edit: (String) throws -> Void
    ) throws {
        fixture = try ProjectCopyPublishTests.seeded()
        try seed(fixture)
        let log = fixture.config.appendingPathComponent("life.jsonl")
        let directory = try #require(WorkingDirectory(validating: fixture.project))
        let supervisor = try WorkspaceSessionSupervisor.open(
            directory, lifecycleLog: .file(log), runtimeLog: fixture.config.appendingPathComponent("runtime.jsonl"),
            reviewConfigDirectory: fixture.config
        ).get()
        id = supervisor.id.rawValue
        copy = supervisor.protectedPath
        try edit(copy)
        supervisor.abandonForCrashSimulation()
    }

    var log: URL { fixture.config.appendingPathComponent("life.jsonl") }
    var runtimeLog: URL { fixture.config.appendingPathComponent("runtime.jsonl") }
    var snapshot: URL { WorkspaceRecovery.snapshotURL(directory: fixture.config, id: id) }
    var token: String { String((copy as NSString).lastPathComponent.dropFirst("copy-".count)) }
    var keptName: String { "kept-" + token }
    var kept: String { (copy as NSString).deletingLastPathComponent + "/" + keptName }

    func directory() throws -> WorkingDirectory { try #require(WorkingDirectory(validating: fixture.project)) }

    func recover() -> WorkspaceRecoveryOutcome {
        WorkingDirectory(validating: fixture.project).map {
            WorkspaceRecovery.recover($0, lifecycleLog: log, runtimeLog: runtimeLog)
        } ?? .failed
    }

    func settlement() throws -> ProjectCopyRecovery {
        let identity = try #require(WorkspaceLifecycleLog.records(at: log).first?.identity)
        return ProjectCopyRecovery(
            project: fixture.project, copy: try #require(identity.copy), snapshotPath: identity.snapshotPath,
            snapshotInode: identity.snapshotInode)
    }

    /// The landing its host had begun. False when it was over before `cut`.
    @discardableResult
    func land(swaps: Bool, until cut: Cut) throws -> Bool {
        let snapshot = try JSONDecoder().decode(ProjectCopySnapshot.self, from: Data(contentsOf: snapshot))
        let baseline = try #require(snapshot.baseline)
        let (project, copy, name) = (fixture.project, copy, ProjectTree.rollbackPrefix + token)
        return try park(at: cut) {
            guard let folder = ProjectTree.openFolder(project, in: AT_FDCWD),
                let box = ProjectTree.openFolder(copy, in: AT_FDCWD), let info = ProjectTree.info(folder.raw)
            else { return }
            let look = ProjectCopyLook(
                project: LiveProject(folder: folder.raw, device: UInt64(info.st_dev)), box: box.raw)
            _ = ProjectCopyPublish(look: look, baseline: baseline, rollback: name, swaps: swaps).run()
        }
    }

    /// Changes every line of the log.
    func rewriteLog(_ change: (inout [String: Any]) -> Void) throws {
        let lines = try #require(ProjectCopyFixture.text(log.path)).split(separator: "\n")
        let changed = try lines.map { line -> String in
            var object = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            change(&object)
            return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        }
        try ProjectCopyFixture.write(log.path, changed.joined(separator: "\n") + "\n")
    }

    func expectNothingElseLeft(copies: [String]) {
        #expect(fixture.rollbacks.isEmpty)
        #expect(fixture.copies == copies)
        #expect(FileManager.default.fileExists(atPath: snapshot.path) == false)
        #expect(recover() == .clean)
    }
}
#endif
