#if os(Linux)
import Foundation
import Glibc
import RVDomain
import RVIsolationCore
import RVTestLaws
import Testing
@testable import RVIsolation

/// What a box brings home to a project that stayed in use (Linux): the
/// review, and the landing it is for.
@Suite("Landing in a project in use")
struct ProjectCopyReviewTests {
    @Test func theRecordSaysWhereBothTreesAre() throws {
        let box = try OpenLinuxBox { try $0.write("a", "one") }
        let source = try box.source()
        #expect(source.project == box.fixture.project && source.savedRoot == source.project)
        #expect(source.boxRoot == box.root && source.boxRoot != source.project)
        #expect(source.rootsMatch(boxRoot: source.boxRoot))
        #expect(source.rootsMatch(boxRoot: source.project) == false)
        #expect(try source.review(boxRoot: box.root).isEmpty)
        try #require(rename(box.root, box.root + "-moved") == 0)
        #expect(source.rootsMatch(boxRoot: source.boxRoot) == false)
        let failure = #expect(throws: BoxHomecomingSource.Failure.self) { try source.review(boxRoot: box.root) }
        guard case .unreadable = failure else {
            Issue.record("a copy that is gone was read")
            return
        }
        try #require(rename(box.root + "-moved", box.root) == 0)
        try #require(rename(box.fixture.project, box.fixture.outside) == 0)
        try FileManager.default.createDirectory(atPath: box.fixture.project, withIntermediateDirectories: true)
        #expect(source.rootsMatch(boxRoot: source.boxRoot) == false)
    }

    /// A record is only trusted for a copy that rv could have made.
    @Test func aRecordOfAnotherFolderIsNoSource() throws {
        let box = try OpenLinuxBox { try $0.write("a", "one") }
        let created = try #require(box.records.first)
        let source = { (change: (inout WorkspaceLifecycleRecord) -> Void) in
            var record = created
            change(&record)
            return BoxHomecomingSource.find(workspace: record.workspace, in: [record])
        }
        #expect(source { _ in } != nil)
        #expect(source { $0.identity?.copy?.path = "/home/someone/boxes/copy-abc" } == nil)
        #expect(source { $0.identity?.savedPath = "/tmp/.rv-saved-abc" } == nil)
        #expect(source { $0.identity?.copy = nil } == nil)
    }

    @Test func onlyWhatTheBoxChangedIsShown() throws {
        let box = try OpenLinuxBox { fixture in
            for name in ["a", "gone", "mode", "yours", "both", "same", "d/kept", "old/x"] {
                try fixture.write(name, "1\n")
            }
            try #require(mkfifo(fixture.project + "/pipe", 0o600) == 0)
        }
        // You, meanwhile: edits, new files, one more pipe, a folder gone.
        try box.fixture.write("yours", "mine\n")
        try box.fixture.write("mine/new", "mine\n")
        try box.fixture.write("both", "mine\n")
        try box.fixture.write("both.from-box", "mine too\n")
        try box.fixture.write("same", "same\n")
        try #require(mkfifo(box.fixture.project + "/late", 0o600) == 0)
        try FileManager.default.removeItem(atPath: box.fixture.project + "/old")
        // The box.
        try box.write("a", "1\n2\n")
        try box.write("new/n", "n\n")
        try box.write("both", "box\n")
        try box.write("same", "same\n")
        try box.write("target/debug.o", "o")
        try box.write("Cargo.toml", "")
        try #require(unlink(box.root + "/gone") == 0 && chmod(box.root + "/mode", 0o755) == 0)
        try #require(symlink("/etc/passwd", box.root + "/out") == 0 && mkfifo(box.root + "/sock", 0o600) == 0)
        let review = try box.source().review(boxRoot: box.root)
        #expect(Set(review.items.map(\.id)) == ["Cargo.toml", "a", "gone", "mode", "new/"])
        #expect(review.items.first { $0.id == "a" }?.lines == BoxLineCount(added: 1, removed: 0))
        #expect(review.items.first { $0.id == "gone" }?.kind == .removed)
        #expect(review.items.first { $0.id == "mode" }?.lines == .zero)
        #expect(review.yours.map(\.relative) == ["both"] && review.yours.first?.beside == "both.from-box-2")
        #expect(review.refused.map(\.kind) == [
            .cannotComeHome(.linkLeavesProject), .cannotComeHome(.special),
        ])
        #expect(review.blocked.isEmpty && review.replaced.isEmpty)
        #expect(review.buildOutput == ["target"])
    }

    /// Editors save by putting a new file in the old one's place. On the Mac
    /// that stops a landing; here it is one more edit of yours.
    @Test func aFileYouReplacedIsNoHindrance() throws {
        let box = try OpenLinuxBox { fixture in
            try fixture.write("a", "one")
            try fixture.write("b", "one")
        }
        try ProjectCopyFixture.write(box.fixture.project + "/a", "mine", inPlace: false)
        try box.write("b", "box")
        guard case .landed(let record, _) = BoxLanding.run(try box.machine()) else {
            Issue.record("it did not land")
            return
        }
        #expect(record.files == 1 && box.fixture.text("a") == "mine" && box.fixture.text("b") == "box")
        #expect(record.project == box.fixture.project && box.fixture.copies.isEmpty)
        let undo = try #require(record.undo)
        #expect(ProjectCopyFixture.text(undo + "/before/b") == "one")
        #expect(box.records.last?.kind == .closed)
    }

    @Test func aFileThatBecameAFolderStopsOnlyWhereTheBoxChangedItToo() throws {
        let box = try OpenLinuxBox { fixture in
            try fixture.write("a", "one")
            try fixture.write("b", "one")
        }
        for name in ["a", "b"] {
            try #require(unlink(box.fixture.project + "/" + name) == 0)
            try box.fixture.write(name + "/inside", "mine")
        }
        #expect(try box.source().review(boxRoot: box.root).isEmpty)
        try box.write("b", "box")
        #expect(BoxLanding.run(try box.machine()) == .blocked(["b"]))
        #expect(box.fixture.text("a/inside") == "mine" && box.isOpen)
    }

    @Test func whatWouldRunHereStaysOut() throws {
        let box = try OpenLinuxBox { fixture in
            try fixture.write(".git/config", "[core]\n\thooksPath = \(fixture.project)/tools\n")
            try fixture.write("tools/pre-commit", "old\n")
        }
        try box.write("tools/pre-commit", "new\n")
        try box.write(".git/hooks/pre-push", "hook\n")
        try box.write("a", "a\n")
        guard case .landed(let record, _) = BoxLanding.run(try box.machine()) else {
            Issue.record("it did not land")
            return
        }
        #expect(record.held == [".git/hooks/pre-push", "tools/pre-commit"])
        #expect(box.fixture.text("tools/pre-commit") == "old\n" && box.fixture.text("a") == "a\n")
        #expect(box.fixture.text(".git/hooks/pre-push") == nil)
        let kept = try #require(record.heldIn)
        #expect(ProjectCopyFixture.text(kept + "/files/tools/pre-commit") == "new\n")
    }

    /// Edits you make in the very moment it lands. One that has nothing to do
    /// with the box is just yours; one of the same file leaves the box open,
    /// and the next try puts both versions side by side.
    @Test func anEditWhileItLandsIsNeverLost() throws {
        let box = try OpenLinuxBox { fixture in
            try fixture.write("a", "one")
            try fixture.write("log", "one")
        }
        try box.write("a", "box")
        let fixture = box.fixture
        let machine = try box.machine { step in
            guard case .bringingHome = step else { return }
            try? fixture.write("a", "mine")
            try? fixture.write("log", "mine")
        }
        guard case .editedWhileLanding(["a"], _) = BoxLanding.run(machine) else {
            Issue.record("it landed over an edit")
            return
        }
        #expect(fixture.text("a") == "mine" && box.isOpen)
        guard case .landed(let record, _) = BoxLanding.run(try box.machine()) else {
            Issue.record("the second try did not land")
            return
        }
        #expect(record.yours == ["a"])
        #expect(fixture.text("a") == "mine" && fixture.text("a.from-box") == "box" && fixture.text("log") == "mine")
    }

    @Test func maskedKeysComeHomeAsTheyWere() throws {
        let key = "sk-ant-" + String(repeating: "x7Kq", count: 10)
        let box = try OpenLinuxBox { fixture in
            try fixture.write(".env", "ANTHROPIC_API_KEY=\(key)\n")
            try fixture.write("sub/.env", "ANTHROPIC_API_KEY=\(key)\n")
        }
        let masked = try #require(box.text(".env"))
        #expect(masked.contains(key) == false)
        #expect(try box.source().review(boxRoot: box.root).isEmpty)
        // Written again with the same text, and with a line more.
        try box.write("sub/.env", masked)
        try box.write(".env", masked + "B=2\n")
        guard case .landed(let record, _) = BoxLanding.run(try box.machine()) else {
            Issue.record("it did not land")
            return
        }
        #expect(record.files == 1)
        #expect(box.fixture.text(".env") == "ANTHROPIC_API_KEY=\(key)\nB=2\n")
        #expect(box.fixture.text("sub/.env") == "ANTHROPIC_API_KEY=\(key)\n")
    }

    /// Random edits on both sides. What the review does not stop always
    /// lands, whole: the box's change where you left a file alone, and both
    /// versions where you did not.
    @Test(arguments: 1...60) func theReviewSaysWhatHappens(seed: UInt64) throws {
        var random = SplitMix64(seed: seed)
        let names = ["a", "b", "d/a", "d/b", "d/e/a", "f/a", "f/b", "g"]
        let first = names.filter { _ in Bool.random(using: &random) }
        let box = try OpenLinuxBox { fixture in
            for name in first { try fixture.write(name, "start \(name)") }
        }
        let start = ProjectCopyPublishTests.files(box.fixture.project)
        try ProjectCopyPublishTests.shake(box.root, names: names, word: "box", &random)
        try ProjectCopyPublishTests.shake(box.fixture.project, names: names, word: "yours", &random)
        let theirs = ProjectCopyPublishTests.files(box.root)
        let yours = ProjectCopyPublishTests.files(box.fixture.project)
        let review = try box.source().review(boxRoot: box.root)
        let outcome = BoxLanding.run(try box.machine())
        let now = ProjectCopyPublishTests.files(box.fixture.project)
        guard review.blocked.isEmpty else {
            #expect(outcome == .blocked(review.blocked), "seed \(seed)")
            #expect(now == yours && box.isOpen)
            return
        }
        guard case .landed(let record, _) = outcome else {
            Issue.record("seed \(seed): \(outcome)")
            return
        }
        #expect(record.files == review.fileCount)
        let beside = Dictionary(uniqueKeysWithValues: review.yours.map { ($0.relative, $0.beside ?? "") })
        for name in Set(start.keys).union(theirs.keys).union(yours.keys) {
            let expected: String? = switch (theirs[name] == start[name], yours[name] == start[name]) {
            case (true, _): yours[name]
            case (false, true): theirs[name]
            case (false, false): yours[name] ?? theirs[name]
            }
            #expect(now[name] == expected, "seed \(seed), \(name)")
            if let other = beside[name] { #expect(now[other] == theirs[name], "seed \(seed), \(other)") }
        }
        #expect(now.count == Set(now.keys).subtracting(beside.values).count + beside.count)
        // Nothing the review leaves out landed, and all it lists did.
        for name in Set(now.keys).union(yours.keys) where now[name] != yours[name] {
            let listed = review.items.flatMap(\.changes).map(\.relative) + beside.values
            #expect(listed.contains(name), "seed \(seed): \(name) landed unseen")
        }
    }
}

/// An open workspace on a project of a test's own (Linux), with all that rv
/// keeps about it in the test's folder.
final class OpenLinuxBox {
    let fixture: ProjectCopyFixture
    let supervisor: WorkspaceSessionSupervisor

    init(_ fill: (ProjectCopyFixture) throws -> Void) throws {
        fixture = try ProjectCopyFixture()
        try fill(fixture)
        supervisor = try Self.open(fixture)
    }

    private static func open(_ fixture: ProjectCopyFixture) throws -> WorkspaceSessionSupervisor {
        let directory = try #require(WorkingDirectory(validating: fixture.project))
        return try WorkspaceSessionSupervisor.open(
            directory, lifecycleLog: .file(WorkspaceHostLocation.lifecycleLog(in: fixture.config)),
            runtimeLog: WorkspaceHostLocation.runtimeLog(in: fixture.config),
            instanceJournal: .file(fixture.config.appendingPathComponent("instances.jsonl"))
        ).get()
    }

    /// The project's next box.
    func reopen() throws -> WorkspaceSessionSupervisor { try Self.open(fixture) }

    /// Where its VM's holder keeps things.
    func layout() throws -> BoxProjectVMLayout {
        try #require(BoxVMHomecoming.layout(configDirectory: fixture.config, workspace: fixture.project))
    }

    private var log: URL { WorkspaceHostLocation.lifecycleLog(in: fixture.config) }

    var records: [WorkspaceLifecycleRecord] { WorkspaceLifecycleLog.records(at: log) }
    var root: String { supervisor.protectedPath }
    var isOpen: Bool { supervisor.snapshot.phase.acceptsRuntime }

    func source() throws -> BoxHomecomingSource {
        try #require(BoxHomecomingSource.read(workspace: supervisor.id.rawValue, lifecycleLog: log))
    }

    func write(_ relative: String, _ text: String) throws {
        try ProjectCopyFixture.write(root + "/" + relative, text)
    }

    func text(_ relative: String) -> String? { ProjectCopyFixture.text(root + "/" + relative) }

    func machine(step: @escaping (BoxLanding.Step) -> Void = { _ in }) throws -> BoxLandingMachine {
        let source = try source()
        return BoxLandingMachine(
            source: source, boxRoot: source.boxRoot, trash: BoxTrash(configDirectory: fixture.config),
            log: BoxLandingLog(configDirectory: fixture.config), agent: "claude", by: .you, now: Date.init,
            stillRunning: { [supervisor] in supervisor.runtimeFacts().count(where: \.running) }, letIn: { _ in [] },
            step: step,
            close: { [supervisor] in
                guard case .failure(let error) = supervisor.close() else { return nil }
                return BoxLanding.CloseRefusal(reason: String(describing: error), retainedImage: nil)
            })
    }
}
#endif
