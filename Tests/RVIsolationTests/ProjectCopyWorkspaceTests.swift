#if os(Linux)
import Foundation
import Glibc
import RVDomain
import Synchronization
import Testing
@testable import RVIsolation

/// A whole workspace on rv's private copy (Linux): what its host opens,
/// records and lands. Its commands run in a VM, which `WorkspaceClient`
/// tests cover; here the test writes where the box's files come home.
@Suite("Workspace on a private copy")
struct ProjectCopyWorkspaceTests {
    private func open(
        _ fixture: ProjectCopyFixture, configuration: URL?
    ) -> Result<WorkspaceSessionSupervisor, WorkspaceSessionError> {
        guard let directory = WorkingDirectory(validating: fixture.project) else {
            return .failure(.apply(.workspaceMustBeAbsolute))
        }
        return WorkspaceSessionSupervisor.open(
            directory, lifecycleLog: .file(log(fixture)),
            runtimeLog: fixture.config.appendingPathComponent("runtime.jsonl"), reviewConfigDirectory: configuration)
    }

    private func log(_ fixture: ProjectCopyFixture) -> URL { fixture.config.appendingPathComponent("life.jsonl") }

    @Test func theProjectStaysInUseWhileItsBoxIsOpen() throws {
        let fixture = try ProjectCopyFixture()
        let key = "sk-ant-" + String(repeating: "x7Kq", count: 10)
        try fixture.write("a", "one")
        try fixture.write(".env", "ANTHROPIC_API_KEY=\(key)\n")
        let supervisor = try open(fixture, configuration: fixture.config).get()
        let copy = supervisor.protectedPath
        #expect(copy.hasPrefix(fixture.config.path + "/boxes/"))
        #expect(supervisor.snapshot.originalPath.rawValue == fixture.project)
        #expect(ProjectCopyFixture.text(copy + "/a") == "one")
        #expect(ProjectCopyFixture.text(copy + "/.env")?.contains(key) == false)
        #expect(supervisor.boxCopyMask.withLock { $0.swaps.map(\.value) } == [key])
        #expect(supervisor.cwdAnchoredToVolume(fixture.project))
        #expect(supervisor.cwdAnchoredToVolume(copy) == false)

        try fixture.write("yours", "yours")
        try ProjectCopyFixture.write(copy + "/a", "box")
        #expect(supervisor.savedFile("a") == Data("one".utf8))
        guard case .success = supervisor.close() else {
            Issue.record("the box did not close")
            return
        }
        #expect(fixture.text("a") == "box" && fixture.text("yours") == "yours")
        #expect(fixture.text(".env") == "ANTHROPIC_API_KEY=\(key)\n")
        #expect(fixture.copies.isEmpty)
        let records = WorkspaceLifecycleLog.records(at: log(fixture))
        #expect(records.map(\.kind) == [.created, .closed])
        #expect(records.allSatisfy { $0.originalPath == fixture.project && $0.protectedPath == copy })
        let identity = try #require(records.first?.identity)
        #expect(identity.copy?.path == copy && identity.savedPath == fixture.project && identity.disk.isEmpty)
    }

    /// Looking at the project rewrites git's index there, and so does every
    /// commit in the box.
    @Test func commitsLandInAProjectYouLookedAt() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("a", "one\n")
        try fixture.write("b", "one\n")
        try GitFixture.run(fixture.project, ["init", "-q", "-b", "main"])
        try GitFixture.run(fixture.project, ["add", "-A"])
        try GitFixture.run(fixture.project, ["commit", "-qm", "first"])
        let supervisor = try open(fixture, configuration: fixture.config).get()
        let copy = supervisor.protectedPath

        try ProjectCopyFixture.write(copy + "/a", "box\n")
        try GitFixture.run(copy, ["commit", "-qam", "from the box"])
        let index = try #require(FileManager.default.contents(atPath: fixture.project + "/.git/index"))
        try ProjectCopyFixture.write(fixture.project + "/b", "one\n", inPlace: false)
        try GitFixture.run(fixture.project, ["update-index", "--refresh"])
        #expect(FileManager.default.contents(atPath: fixture.project + "/.git/index") != index)
        // To another branch and back: only git's notes say so.
        try GitFixture.run(fixture.project, ["checkout", "-qb", "mine"])
        try GitFixture.run(fixture.project, ["checkout", "-q", "main"])
        #expect(fixture.text(".git/logs/HEAD") != ProjectCopyFixture.text(copy + "/.git/logs/HEAD"))

        try supervisor.close().get()
        #expect(try GitFixture.run(fixture.project, ["log", "--format=%s"]) == "from the box\nfirst\n")
        #expect(try GitFixture.run(fixture.project, ["status", "--porcelain"]) == "")
        try GitFixture.run(fixture.project, ["fsck", "--strict"])
        #expect(fixture.text(".git/logs/HEAD")?.contains("mine") == true)
        #expect(fixture.text("a") == "box\n" && fixture.text("b") == "one\n")
    }

    @Test func aRefusedLandingSaysWhereTheWorkIs() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("a", "one")
        let supervisor = try open(fixture, configuration: fixture.config).get()
        try ProjectCopyFixture.write(supervisor.protectedPath + "/a", "box")
        try fixture.write("a", "yours")
        guard case .failure(.publishRejected(let kept, let reason)) = supervisor.close() else {
            Issue.record("both sides changed the file, and one was lost")
            return
        }
        #expect(ProjectCopyFixture.text(kept + "/a") == "box" && fixture.text("a") == "yours")
        #expect(reason == "nothing was published and the project directory is unchanged: "
            + "a changed in the box and in the project while the box was open")
        // The box is over, so its host goes, and the next one opens at once.
        #expect(supervisor.isOver && WorkspaceLifecycleLog.records(at: log(fixture)).last?.kind == .closed)
        guard case .failure(.publishRejected(let again, _)) = supervisor.close() else {
            Issue.record("a second close said something else")
            return
        }
        #expect(again == kept)
        let next = try open(fixture, configuration: fixture.config).get()
        #expect(ProjectCopyFixture.text(next.protectedPath + "/a") == "yours")
        #expect((try? next.close().get()) != nil && ProjectCopyFixture.text(kept + "/a") == "box")
    }

    /// Someone moved the copy away: nothing lands, and the host does not
    /// stay. The next start looks for what is left.
    @Test func aBoxWhoseCopyIsGoneEndsItsHost() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("a", "one")
        let supervisor = try open(fixture, configuration: fixture.config).get()
        #expect(supervisor.isOver == false)
        let copy = supervisor.protectedPath
        #expect(rename(copy, copy + ".mine") == 0)
        guard case .failure(.cleanupFailed) = supervisor.close() else {
            Issue.record("it closed without its copy")
            return
        }
        #expect(supervisor.isOver && supervisor.snapshot.phase == .closing)
        #expect(WorkspaceLifecycleLog.records(at: log(fixture)).last?.kind == .created)
        #expect(fixture.text("a") == "one")
    }

    /// The next box is a new copy of the project as it is, and the work of
    /// the one that died waits beside it.
    @Test func aBoxWhoseHostDiedDoesNotStopTheNext() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("a", "one")
        let supervisor = try open(fixture, configuration: fixture.config).get()
        let copy = supervisor.protectedPath
        try ProjectCopyFixture.write(copy + "/a", "box")
        supervisor.abandonForCrashSimulation()
        let next = try open(fixture, configuration: fixture.config).get()
        #expect(next.id != supervisor.id && next.protectedPath != copy)
        #expect(ProjectCopyFixture.text(next.protectedPath + "/a") == "one" && fixture.text("a") == "one")
        #expect(ProjectCopyFixture.text(copy.replacingOccurrences(of: "/copy-", with: "/kept-") + "/a") == "box")
        guard case .success = next.close() else {
            Issue.record("the next box did not close")
            return
        }
        #expect(fixture.copies.count == 1)
    }

    @Test func withoutAFolderOfItsOwnNothingOpens() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("a", "one")
        guard case .failure(.apply(.workspaceInodeBoundaryFailed)) = open(fixture, configuration: nil) else {
            Issue.record("a box opened without a place for its copy")
            return
        }
        #expect(fixture.text("a") == "one")
    }

    /// Boxes on Linux are not open yet (`LinuxBoxSupport`).
    @Test(.enabled(if: LinuxBoxSupport.isOpen(.workspaceRun) == false)) func theProductionDoorIsStillShut() throws {
        let fixture = try ProjectCopyFixture()
        let directory = try #require(WorkingDirectory(validating: fixture.project))
        guard case .failure(.apply(.containedGuaranteesUnsupported)) = WorkspaceSessionSupervisor.open(directory) else {
            Issue.record("the production door opened")
            return
        }
    }
}
#endif
