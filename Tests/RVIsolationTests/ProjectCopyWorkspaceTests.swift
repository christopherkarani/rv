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
    }

    /// Until rv recovers a copy (its next step), a workspace whose host died
    /// must not be opened over: its work is only in that copy.
    @Test func aWorkspaceWhoseHostDiedIsNotOpenedOver() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("a", "one")
        let supervisor = try open(fixture, configuration: fixture.config).get()
        let copy = supervisor.protectedPath
        try ProjectCopyFixture.write(copy + "/a", "box")
        supervisor.abandonForCrashSimulation()
        guard case .failure(.unresolvedWorkspace) = open(fixture, configuration: fixture.config) else {
            Issue.record("a second box opened over unlanded work")
            return
        }
        #expect(ProjectCopyFixture.text(copy + "/a") == "box" && fixture.text("a") == "one")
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

    /// The host has no command to run on Linux yet.
    @Test func theProductionDoorIsStillShut() throws {
        let fixture = try ProjectCopyFixture()
        let directory = try #require(WorkingDirectory(validating: fixture.project))
        guard case .failure(.apply(.containedGuaranteesUnsupported)) = WorkspaceSessionSupervisor.open(directory) else {
            Issue.record("the production door opened")
            return
        }
    }
}
#endif
