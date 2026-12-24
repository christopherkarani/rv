#if canImport(Darwin)
import Darwin
#endif
import Foundation
import RVDomain
import Synchronization
import Testing
@testable import RVIsolation
@testable import RVIsolationCore

#if os(macOS)
@Suite("Workspace recovery", .serialized)
struct WorkspaceRecoveryTests {
    @Test func cleanRecoveryDoesNotTouchTheProject() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let marker = tree.workspaceURL.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: marker)
        let logs = RecoveryLogs(tree: tree)
        let directory = try workspace(tree)
        let outcome = WorkspaceRecovery.recover(directory, lifecycleLog: logs.life, runtimeLog: logs.runtime)
        #expect(outcome == .clean)
        #expect(try String(contentsOf: marker, encoding: .utf8) == "keep")
        let names = try FileManager.default.contentsOfDirectory(atPath: tree.rootURL.path)
        #expect(names.contains { $0 == "workspace-gates" || $0 == "workspace-snapshots" } == false)
    }

    @Test func tornTrailingLineKeepsTheEarlierWorkspaceVisible() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let logs = RecoveryLogs(tree: tree)
        let id = UUID()
        let record = sampleRecord(kind: .created, id: id, path: tree.workspaceURL.path, at: 10)
        #expect(succeeded(WorkspaceLifecycleLog.append(record, to: logs.life)))
        try appendRaw("{\"torn\"", to: logs.life)
        guard case .decoded(let read) = WorkspaceLifecycleLog.load(at: logs.life) else {
            Issue.record("torn log must stay readable")
            return
        }
        #expect(read.tornTrailing)
        #expect(read.records.contains { $0.workspace == id && $0.kind == .created })
        let assessment = WorkspaceRecovery.assess(try workspace(tree), lifecycleLog: logs.life)
        #expect(assessment != .clean)
    }

    @Test func tornLineAloneIsNotACleanHistory() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let logs = RecoveryLogs(tree: tree)
        try Data("{\"torn\"".utf8).write(to: logs.life)
        let assessment = WorkspaceRecovery.assess(try workspace(tree), lifecycleLog: logs.life)
        guard case .blocked(let block) = assessment else {
            Issue.record("a torn log must not look clean, got \(assessment)")
            return
        }
        #expect(block.reason == .tornLog)
        let recovered = WorkspaceRecovery.recover(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime)
        #expect(recovered == .blocked(block))
    }

    @Test func closedHistoryWithATornTailIsNotClean() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let logs = RecoveryLogs(tree: tree)
        let id = UUID()
        let path = tree.workspaceURL.path
        #expect(succeeded(WorkspaceLifecycleLog.append(sampleRecord(kind: .created, id: id, path: path, at: 10), to: logs.life)))
        #expect(succeeded(WorkspaceLifecycleLog.append(sampleRecord(kind: .closed, id: id, path: path, at: 11), to: logs.life)))
        try appendRaw("{\"next\"", to: logs.life)
        let assessment = WorkspaceRecovery.assess(try workspace(tree), lifecycleLog: logs.life)
        guard case .blocked(let block) = assessment else {
            Issue.record("torn tail after close must not look clean, got \(assessment)")
            return
        }
        #expect(block.reason == .tornLog)
    }

    @Test func reusedProcessGroupIsNotKilled() throws {
        let pid = try spawnGroupSleep()
        defer { _ = kill(-pid, SIGKILL) }
        let fact = try #require(ProcessGroupRecovery.capture(pid: pid))
        let wrong = RecordedProcessGroup(
            runtime: UUID(),
            pgid: fact.pgid,
            startSeconds: fact.startSeconds &+ 50,
            startMicroseconds: fact.startMicroseconds
        )
        #expect(succeeded(ProcessGroupRecovery.terminate(wrong)))
        #expect(kill(pid, 0) == 0)
        // Init's group and non-positive ids are unrepresentable: construction
        // is the check, so no terminate call can name them.
        #expect(ValidatedPGID(1) == nil)
        #expect(ValidatedPGID(0) == nil)
        #expect(ValidatedPGID(-1) == nil)
        #expect(ValidatedPGID(42)?.rawValue == 42)
    }

    @Test func provenProcessGroupIsKilled() throws {
        let pid = try spawnGroupSleep()
        let fact = try #require(ProcessGroupRecovery.capture(pid: pid))
        let owned = RecordedProcessGroup(
            runtime: UUID(),
            pgid: fact.pgid,
            startSeconds: fact.startSeconds,
            startMicroseconds: fact.startMicroseconds
        )
        #expect(succeeded(ProcessGroupRecovery.terminate(owned)))
        #expect(waitUntil(seconds: 5) {
            var status: Int32 = 0
            return waitpid(pid, &status, WNOHANG) == pid || processIsGone(pid)
        })
    }

    @Test func liveOwnerRefusesASecondWorkspace() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let logs = RecoveryLogs(tree: tree)
        let opened = try openWorkspace(tree, logs: logs)
        defer { _ = opened.supervisor.close() }
        let running = try launch(opened, script: "printf owned > owned.txt; /bin/sleep 30")
        #expect(waitFor(tree.workspaceURL.appendingPathComponent("owned.txt")))
        let pid = try #require(running.session.child?.pid)
        switch WorkspaceSessionSupervisor.open(
            try workspace(tree),
            lifecycleLog: .file(logs.life),
            runtimeLog: logs.runtime
        ) {
        case .failure(.ownedByLiveProcess(let id)):
            #expect(id == opened.supervisor.id.rawValue)
        case .failure(let error):
            Issue.record("live owner must refuse, got \(error)")
        case .success:
            Issue.record("live owner must refuse a second workspace")
        }
        #expect(kill(pid, 0) == 0)
        #expect(savedNames(in: tree).count == 1)
        #expect(opened.supervisor.snapshot.phase == .active)
    }

    @Test func orphanWithoutAChildPreservesTheNewFileAndMintsANewWorkspace() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let logs = RecoveryLogs(tree: tree)
        let opened = try openWorkspace(tree, logs: logs)
        let oldID = opened.supervisor.id.rawValue
        let device = opened.supervisor.volumeDevice
        _ = try launch(opened, script: "printf preserved > only-on-volume.txt")
        #expect(waitFor(tree.workspaceURL.appendingPathComponent("only-on-volume.txt")))
        #expect(waitUntil(seconds: 10) { ended(oldID, in: logs.life) })
        opened.supervisor.abandonForCrashSimulation()
        let reopened = try WorkspaceSessionSupervisor.open(
            try workspace(tree),
            lifecycleLog: .file(logs.life),
            runtimeLog: logs.runtime
        ).get()
        defer { _ = reopened.close() }
        #expect(reopened.id.rawValue != oldID)
        #expect(try String(contentsOf: tree.workspaceURL.appendingPathComponent("only-on-volume.txt"), encoding: .utf8) == "preserved")
        let records = WorkspaceLifecycleLog.records(at: logs.life)
        #expect(records.contains { $0.workspace == oldID && $0.kind == .recoveryCompleted })
        #expect(records.contains { $0.workspace == oldID && $0.kind == .closed })
        #expect(records.contains { $0.workspace == reopened.id.rawValue && $0.kind == .created })
        #expect(records.contains { $0.kind == .recoveryBegan && $0.workspace == reopened.id.rawValue } == false)
        #expect(succeeded(reopened.close()))
        #expect(try String(contentsOf: tree.workspaceURL.appendingPathComponent("only-on-volume.txt"), encoding: .utf8) == "preserved")
        #expect(savedNames(in: tree).isEmpty)
        #expect(workspacePathIdentity(tree.workspaceURL.path)?.device != device)
        #expect(WorkspaceRecovery.recover(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime) == .clean)
    }

    @Test func liveChildDiesBeforePublish() throws {
        let tree = try ContainmentTree()
        defer { cleanupVolume(in: tree) }
        let logs = RecoveryLogs(tree: tree)
        let opened = try openWorkspace(tree, logs: logs)
        let running = try launch(opened, script: "printf preserved > only-on-volume.txt; /bin/sleep 60")
        #expect(waitFor(tree.workspaceURL.appendingPathComponent("only-on-volume.txt")))
        let pid = try #require(running.session.child?.pid)
        let created = try createdRecord(logs.life, workspace: opened.supervisor.id.rawValue)
        opened.supervisor.abandonForCrashSimulation()
        let interrupted = WorkspaceRecovery.recover(
            try workspace(tree),
            lifecycleLog: logs.life,
            runtimeLog: logs.runtime,
            fault: WorkspaceRecoveryFault(boundary: .afterChildTeardown)
        )
        #expect(interrupted == .interrupted(.afterChildTeardown))
        #expect(waitUntil(seconds: 5) { processIsGone(pid) })
        let savedFile = try #require(created.identity).savedPath.appendingPath("only-on-volume.txt")
        #expect(FileManager.default.fileExists(atPath: savedFile) == false)
        #expect(FileManager.default.fileExists(atPath: tree.workspaceURL.appendingPathComponent("only-on-volume.txt").path))
        let finished = WorkspaceRecovery.recover(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime)
        #expect(finished == .recovered(opened.supervisor.id.rawValue))
        #expect(try String(contentsOf: tree.workspaceURL.appendingPathComponent("only-on-volume.txt"), encoding: .utf8) == "preserved")
        #expect(processIsGone(pid))
    }

    @Test func publicationConflictKeepsBothCopies() throws {
        let tree = try ContainmentTree()
        defer { cleanupVolume(in: tree) }
        try Data("before\n".utf8).write(to: tree.workspaceURL.appendingPathComponent("original.txt"))
        let logs = RecoveryLogs(tree: tree)
        let opened = try openWorkspace(tree, logs: logs)
        _ = try launch(opened, script: "printf 'after\\n' > original.txt; printf vol > only-on-volume.txt")
        #expect(waitFor(tree.workspaceURL.appendingPathComponent("only-on-volume.txt")))
        let created = try createdRecord(logs.life, workspace: opened.supervisor.id.rawValue)
        let savedFile = try #require(created.identity).savedPath.appendingPath("original.txt")
        #expect(unlink(savedFile) == 0)
        try Data("replaced".utf8).write(to: URL(fileURLWithPath: savedFile))
        let device = opened.supervisor.volumeDevice
        opened.supervisor.abandonForCrashSimulation()
        let outcome = WorkspaceRecovery.recover(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime)
        guard case .blocked(let block) = outcome else {
            Issue.record("conflict must block, got \(outcome)")
            return
        }
        #expect(block.reason == .publicationConflict)
        #expect(block.workspace == opened.supervisor.id.rawValue)
        #expect(workspacePathIdentity(tree.workspaceURL.path)?.device == device)
        #expect(FileManager.default.fileExists(atPath: tree.workspaceURL.appendingPathComponent("only-on-volume.txt").path))
        #expect(FileManager.default.fileExists(atPath: savedFile))
        #expect(WorkspaceRecovery.recover(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime) == outcome)
        switch WorkspaceSessionSupervisor.open(
            try workspace(tree),
            lifecycleLog: .file(logs.life),
            runtimeLog: logs.runtime
        ) {
        case .failure(.unresolvedWorkspace(let refusal)):
            #expect(refusal.reason == .publicationConflict)
        case .failure(let error):
            Issue.record("unresolved workspace must refuse open, got \(error)")
        case .success:
            Issue.record("unresolved workspace must refuse open")
        }
    }

    @Test func missingMountStaysUnresolved() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let logs = RecoveryLogs(tree: tree)
        let opened = try openWorkspace(tree, logs: logs)
        let created = try createdRecord(logs.life, workspace: opened.supervisor.id.rawValue)
        let identity = try #require(created.identity)
        opened.supervisor.abandonForCrashSimulation()
        detach(identity.disk, mountPoint: tree.workspaceURL.path)
        #expect(waitUntil(seconds: 5) {
            workspacePathIdentity(tree.workspaceURL.path)?.device != identity.volumeDevice
        })
        let outcome = WorkspaceRecovery.recover(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime)
        guard case .blocked(let block) = outcome else {
            Issue.record("missing mount must block, got \(outcome)")
            return
        }
        #expect(block.reason == .missingVolume)
        let closed = WorkspaceLifecycleLog.records(at: logs.life).contains {
            $0.kind == .closed && $0.workspace == opened.supervisor.id.rawValue
        }
        #expect(closed == false)
        #expect(FileManager.default.fileExists(atPath: identity.savedPath))
        #expect(WorkspaceRecovery.recover(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime) == outcome)
    }

    @Test func unrelatedMountIsNotDetached() throws {
        let tree = try ContainmentTree()
        defer { cleanupVolume(in: tree) }
        let logs = RecoveryLogs(tree: tree)
        let opened = try openWorkspace(tree, logs: logs)
        let device = opened.supervisor.volumeDevice
        let created = try createdRecord(logs.life, workspace: opened.supervisor.id.rawValue)
        opened.supervisor.abandonForCrashSimulation()
        let tampered = tree.rootURL.appendingPathComponent("tampered.jsonl")
        try tamper(logs.life, into: tampered) { object in
            object["volumeDevice"] = 1
            var identity = object["identity"] as? [String: Any] ?? [:]
            identity["volumeDevice"] = 1
            identity["mountSource"] = "/dev/disk-not-rv"
            object["identity"] = identity
        }
        let outcome = WorkspaceRecovery.recover(try workspace(tree), lifecycleLog: tampered, runtimeLog: logs.runtime)
        guard case .blocked(let block) = outcome else {
            Issue.record("unrelated mount must block, got \(outcome)")
            return
        }
        #expect(block.reason == .unrelatedMount || block.reason == .ambiguousOwnership)
        #expect(workspacePathIdentity(tree.workspaceURL.path)?.device == device)
        #expect(FileManager.default.fileExists(atPath: try #require(created.identity).savedPath))
    }

    @Test func unrelatedSavedTreeIsNotRestored() throws {
        let tree = try ContainmentTree()
        defer { cleanupVolume(in: tree) }
        let logs = RecoveryLogs(tree: tree)
        let opened = try openWorkspace(tree, logs: logs)
        let created = try createdRecord(logs.life, workspace: opened.supervisor.id.rawValue)
        let saved = try #require(created.identity).savedPath
        let device = opened.supervisor.volumeDevice
        opened.supervisor.abandonForCrashSimulation()
        let tampered = tree.rootURL.appendingPathComponent("tampered-saved.jsonl")
        try tamper(logs.life, into: tampered) { object in
            var identity = object["identity"] as? [String: Any] ?? [:]
            identity["savedInode"] = 1
            object["identity"] = identity
        }
        let outcome = WorkspaceRecovery.recover(try workspace(tree), lifecycleLog: tampered, runtimeLog: logs.runtime)
        guard case .blocked(let block) = outcome else {
            Issue.record("unrelated saved tree must block, got \(outcome)")
            return
        }
        #expect(block.reason == .ambiguousSavedTree || block.reason == .ambiguousOwnership)
        #expect(FileManager.default.fileExists(atPath: saved))
        #expect(workspacePathIdentity(tree.workspaceURL.path)?.device == device)
    }

    @Test(arguments: [
        WorkspaceRecoveryFault.Boundary.afterChildTeardown,
        .afterPublish,
        .afterUnmount,
        .afterOriginalRestoration,
        .beforeTerminalAppend,
    ])
    func partialRecoveryConverges(_ boundary: WorkspaceRecoveryFault.Boundary) throws {
        let tree = try ContainmentTree()
        defer { cleanupVolume(in: tree) }
        let logs = RecoveryLogs(tree: tree)
        let opened = try openWorkspace(tree, logs: logs)
        let id = opened.supervisor.id.rawValue
        _ = try launch(opened, script: "printf preserved > only-on-volume.txt")
        #expect(waitFor(tree.workspaceURL.appendingPathComponent("only-on-volume.txt")))
        #expect(waitUntil(seconds: 10) { ended(id, in: logs.life) })
        let created = try createdRecord(logs.life, workspace: id)
        let identity = try #require(created.identity)
        let savedFile = identity.savedPath.appendingPath("only-on-volume.txt")
        opened.supervisor.abandonForCrashSimulation()
        let first = WorkspaceRecovery.recover(
            try workspace(tree),
            lifecycleLog: logs.life,
            runtimeLog: logs.runtime,
            fault: WorkspaceRecoveryFault(boundary: boundary)
        )
        #expect(first == .interrupted(boundary))
        switch boundary {
        case .afterChildTeardown:
            #expect(FileManager.default.fileExists(atPath: savedFile) == false)
            #expect(FileManager.default.fileExists(atPath: tree.workspaceURL.appendingPathComponent("only-on-volume.txt").path))
        case .afterPublish:
            #expect(FileManager.default.fileExists(atPath: savedFile))
            #expect(workspacePathIdentity(tree.workspaceURL.path)?.device == identity.volumeDevice)
        case .afterUnmount:
            #expect(FileManager.default.fileExists(atPath: savedFile))
            #expect(workspacePathIdentity(tree.workspaceURL.path)?.device != identity.volumeDevice)
        case .afterOriginalRestoration, .beforeTerminalAppend:
            #expect(FileManager.default.fileExists(atPath: savedFile) == false)
            #expect(try String(contentsOf: tree.workspaceURL.appendingPathComponent("only-on-volume.txt"), encoding: .utf8) == "preserved")
        }
        let finishedEarly = WorkspaceLifecycleLog.records(at: logs.life).contains {
            $0.kind == .recoveryCompleted && $0.workspace == id
        }
        #expect(finishedEarly == false)
        #expect(WorkspaceRecovery.recover(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime) == .recovered(id))
        #expect(try String(contentsOf: tree.workspaceURL.appendingPathComponent("only-on-volume.txt"), encoding: .utf8) == "preserved")
        #expect(WorkspaceRecovery.recover(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime) == .clean)
    }

    @Test func canonicalAliasCannotOpenASecondWorkspace() throws {
        let tree = try ContainmentTree()
        defer { cleanupVolume(in: tree) }
        let logs = RecoveryLogs(tree: tree)
        let opened = try openWorkspace(tree, logs: logs)
        let oldID = opened.supervisor.id.rawValue
        _ = try launch(opened, script: "printf preserved > only-on-volume.txt")
        #expect(waitFor(tree.workspaceURL.appendingPathComponent("only-on-volume.txt")))
        opened.supervisor.abandonForCrashSimulation()
        let alias = tree.rootURL.appendingPathComponent("alias-ws")
        #expect(symlink(tree.workspaceURL.path, alias.path) == 0)
        let directory = try #require(WorkingDirectory(validating: alias.path))
        let reopened = try WorkspaceSessionSupervisor.open(
            directory,
            lifecycleLog: .file(logs.life),
            runtimeLog: logs.runtime
        ).get()
        defer { _ = reopened.close() }
        #expect(reopened.id.rawValue != oldID)
        #expect(savedNames(in: tree).count == 1)
        #expect(try String(contentsOf: tree.workspaceURL.appendingPathComponent("only-on-volume.txt"), encoding: .utf8) == "preserved")
        #expect(WorkspaceLifecycleLog.records(at: logs.life).contains { $0.workspace == oldID && $0.kind == .closed })
    }

    @Test func oldCapabilityCannotRunInTheNextWorkspace() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let logs = RecoveryLogs(tree: tree)
        let opened = try openWorkspace(tree, logs: logs)
        let running = try launch(opened, script: "/bin/sleep 30")
        let oldCapability = running.capability
        let oldRuntime = running.id
        let pid = try #require(running.session.child?.pid)
        #expect(waitUntil(seconds: 5) { kill(pid, 0) == 0 })
        opened.supervisor.abandonForCrashSimulation()
        let reopened = try WorkspaceSessionSupervisor.open(
            try workspace(tree),
            lifecycleLog: .file(logs.life),
            runtimeLog: logs.runtime
        ).get()
        defer { _ = reopened.close() }
        #expect(reopened.id != opened.supervisor.id)
        let stale = reopened.submitLegacy(recoveryFrame("sleep 1", capability: oldCapability, claim: oldRuntime), to: oldRuntime)
        #expect(stale == nil)
        let fresh = try launch(
            RecoveryOpen(supervisor: reopened, runtimeLog: logs.runtime, lifeLog: logs.life),
            script: "/bin/sleep 30"
        )
        #expect(fresh.id != oldRuntime)
        let rejected = reopened.submitLegacy(
            recoveryFrame("sleep 1", capability: oldCapability, claim: fresh.id),
            to: fresh.id
        )
        #expect(rejected?.response == .rejected(.invalidCapability))
        #expect(rejected?.execute == nil)
    }

    @Test func normalCloseDoesNotRecordRecovery() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let logs = RecoveryLogs(tree: tree)
        let opened = try openWorkspace(tree, logs: logs)
        defer { _ = opened.supervisor.close() }
        _ = try launch(opened, script: "printf ok > done.txt")
        #expect(waitFor(tree.workspaceURL.appendingPathComponent("done.txt")))
        #expect(succeeded(opened.supervisor.close()))
        let kinds = Set(WorkspaceLifecycleLog.records(at: logs.life).map(\.kind))
        #expect(kinds.contains(.created))
        #expect(kinds.contains(.closed))
        #expect(kinds.contains(.recoveryBegan) == false)
        #expect(kinds.contains(.recoveryCompleted) == false)
        #expect(try String(contentsOf: tree.workspaceURL.appendingPathComponent("done.txt"), encoding: .utf8) == "ok")
    }

    @Test func abandonBlockedConflictRestoresSavedAndDiscardsVolume() throws {
        let tree = try ContainmentTree()
        defer { cleanupVolume(in: tree) }
        try Data("before\n".utf8).write(to: tree.workspaceURL.appendingPathComponent("original.txt"))
        let logs = RecoveryLogs(tree: tree)
        let opened = try openWorkspace(tree, logs: logs)
        let id = opened.supervisor.id.rawValue
        _ = try launch(opened, script: "printf 'after\\n' > original.txt; printf vol > only-on-volume.txt")
        #expect(waitFor(tree.workspaceURL.appendingPathComponent("only-on-volume.txt")))
        let created = try createdRecord(logs.life, workspace: id)
        let savedFile = try #require(created.identity).savedPath.appendingPath("original.txt")
        #expect(unlink(savedFile) == 0)
        try Data("replaced".utf8).write(to: URL(fileURLWithPath: savedFile))
        let device = opened.supervisor.volumeDevice
        opened.supervisor.abandonForCrashSimulation()
        let blocked = WorkspaceRecovery.recover(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime)
        guard case .blocked(let block) = blocked, block.reason == .publicationConflict else {
            Issue.record("conflict must block, got \(blocked)")
            return
        }
        let outcome = WorkspaceRecovery.abandon(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime)
        guard case .abandoned(let report) = outcome else {
            Issue.record("abandon must succeed, got \(outcome)")
            return
        }
        defer { if let image = report.retainedImage { unlink(image) } }
        #expect(report.retainedImage?.contains("rv-rejected-") == true)
        #expect(report.workspace == id)
        #expect(report.volumePresent)
        #expect(report.discardedCount == 2)
        #expect(Set(report.discarded) == ["only-on-volume.txt", "original.txt"])
        #expect(report.retainedCount == 0)
        #expect(report.truncated == false)
        #expect(try String(contentsOf: tree.workspaceURL.appendingPathComponent("original.txt"), encoding: .utf8) == "replaced")
        #expect(FileManager.default.fileExists(atPath: tree.workspaceURL.appendingPathComponent("only-on-volume.txt").path) == false)
        #expect(workspacePathIdentity(tree.workspaceURL.path)?.device != device)
        let records = WorkspaceLifecycleLog.records(at: logs.life).filter { $0.workspace == id }
        #expect(records.contains { $0.kind == .closed })
        #expect(records.contains { $0.kind == .publicationCompleted } == false)
        #expect(WorkspaceRecovery.recover(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime) == .clean)
        #expect(WorkspaceRecovery.abandon(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime) == .refused(.notBlocked))
        let reopened = try WorkspaceSessionSupervisor.open(
            try workspace(tree),
            lifecycleLog: .file(logs.life),
            runtimeLog: logs.runtime
        ).get()
        defer { _ = reopened.close() }
        #expect(reopened.id.rawValue != id)
        #expect(try String(contentsOf: tree.workspaceURL.appendingPathComponent("original.txt"), encoding: .utf8) == "replaced")
    }

    @Test func abandonWithIdenticalContentReportsNothingDiscarded() throws {
        let tree = try ContainmentTree()
        defer { cleanupVolume(in: tree) }
        try Data("shared".utf8).write(to: tree.workspaceURL.appendingPathComponent("target.txt"))
        #expect(symlink("target.txt", tree.workspaceURL.appendingPathComponent("link").path) == 0)
        let logs = RecoveryLogs(tree: tree)
        let opened = try openWorkspace(tree, logs: logs)
        let id = opened.supervisor.id.rawValue
        let created = try createdRecord(logs.life, workspace: id)
        let savedLink = try #require(created.identity).savedPath.appendingPath("link")
        #expect(unlink(savedLink) == 0)
        #expect(symlink("target.txt", savedLink) == 0)
        opened.supervisor.abandonForCrashSimulation()
        let blocked = WorkspaceRecovery.recover(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime)
        guard case .blocked(let block) = blocked, block.reason == .publicationConflict else {
            Issue.record("inode drift must block, got \(blocked)")
            return
        }
        let outcome = WorkspaceRecovery.abandon(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime)
        guard case .abandoned(let report) = outcome else {
            Issue.record("abandon must succeed, got \(outcome)")
            return
        }
        defer { if let image = report.retainedImage { unlink(image) } }
        #expect(report.workspace == id)
        #expect(report.volumePresent)
        #expect(report.discardedCount == 0)
        #expect(report.discarded.isEmpty)
        #expect(report.retainedCount == 0)
        #expect(report.truncated == false)
        #expect(try String(contentsOf: tree.workspaceURL.appendingPathComponent("link"), encoding: .utf8) == "shared")
        #expect(WorkspaceRecovery.recover(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime) == .clean)
    }

    @Test func abandonMissingVolumeRestoresSaved() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        try Data("keep".utf8).write(to: tree.workspaceURL.appendingPathComponent("keep.txt"))
        let logs = RecoveryLogs(tree: tree)
        let opened = try openWorkspace(tree, logs: logs)
        let id = opened.supervisor.id.rawValue
        let created = try createdRecord(logs.life, workspace: id)
        let identity = try #require(created.identity)
        // Unpublished work on the volume, then the mount goes away (logout,
        // reboot) while the image file stays.
        try Data("unpublished".utf8).write(to: tree.workspaceURL.appendingPathComponent("agent.txt"))
        opened.supervisor.abandonForCrashSimulation()
        detach(identity.disk, mountPoint: tree.workspaceURL.path)
        #expect(waitUntil(seconds: 5) {
            workspacePathIdentity(tree.workspaceURL.path)?.device != identity.volumeDevice
        })
        let blocked = WorkspaceRecovery.recover(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime)
        guard case .blocked(let block) = blocked, block.reason == .missingVolume else {
            Issue.record("missing mount must block, got \(blocked)")
            return
        }
        let outcome = WorkspaceRecovery.abandon(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime)
        guard case .abandoned(let report) = outcome else {
            Issue.record("abandon must succeed, got \(outcome)")
            return
        }
        #expect(report.workspace == id)
        #expect(report.volumePresent == false)
        #expect(try String(contentsOf: tree.workspaceURL.appendingPathComponent("keep.txt"), encoding: .utf8) == "keep")
        // The image was kept, not unlinked, and still holds the agent's file.
        let image = try #require(report.retainedImage)
        defer { unlink(image) }
        #expect(identity.imagePath.map { FileManager.default.fileExists(atPath: $0) } == false)
        #expect(salvagedFile(image: image, relative: "agent.txt", root: tree.rootURL) == "unpublished")
        #expect(workspacePathIdentity(tree.workspaceURL.path)?.device != identity.volumeDevice)
        #expect(WorkspaceRecovery.recover(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime) == .clean)
    }

    /// 24 Dec 2026, ~/rv_test: a host died without an end and its owner
    /// lock went with it, so rv could neither open the folder nor close
    /// the box. With no box helper serving the folder, abandon puts the
    /// saved tree back and keeps the volume's image; without that word
    /// from the caller it still refuses.
    @Test func abandonSettlesALostOwnerOnlyWhenNoHelperServesIt() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        try Data("keep".utf8).write(to: tree.workspaceURL.appendingPathComponent("keep.txt"))
        let logs = RecoveryLogs(tree: tree)
        let opened = try openWorkspace(tree, logs: logs)
        let id = opened.supervisor.id.rawValue
        let created = try createdRecord(logs.life, workspace: id)
        let identity = try #require(created.identity)
        try Data("unpublished".utf8).write(to: tree.workspaceURL.appendingPathComponent("agent.txt"))
        opened.supervisor.abandonForCrashSimulation()
        detach(identity.disk, mountPoint: tree.workspaceURL.path)
        #expect(waitUntil(seconds: 5) {
            workspacePathIdentity(tree.workspaceURL.path)?.device != identity.volumeDevice
        })
        #expect(unlink(identity.lockPath) == 0)
        let blocked = WorkspaceRecovery.recover(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime)
        guard case .blocked(let block) = blocked, block.reason == .ambiguousOwnership else {
            Issue.record("a lost owner lock must block, got \(blocked)")
            return
        }
        #expect(WorkspaceRecovery.abandon(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime)
            == .refused(.unsafeReason(.ambiguousOwnership)))
        let outcome = WorkspaceRecovery.abandon(
            try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime, noHelperRuns: true)
        guard case .abandoned(let report) = outcome else {
            Issue.record("abandon must settle a lost owner, got \(outcome)")
            return
        }
        #expect(report.workspace == id)
        #expect(try String(contentsOf: tree.workspaceURL.appendingPathComponent("keep.txt"), encoding: .utf8) == "keep")
        let image = try #require(report.retainedImage)
        defer { unlink(image) }
        #expect(salvagedFile(image: image, relative: "agent.txt", root: tree.rootURL) == "unpublished")
        #expect(WorkspaceRecovery.recover(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime) == .clean)
    }

    @Test func noHelperServesReadsEveryHelperAndRefusesWhatItCannotRead() {
        let other = BoxHelperFacts(pid: 10, startSeconds: 1, workspace: "/tmp/elsewhere")
        let here = BoxHelperFacts(pid: 11, startSeconds: 1, workspace: "/tmp/rv-lost-owner")
        let unknown = BoxHelperFacts(pid: 12, startSeconds: 1, workspace: nil)
        #expect(WorkspaceHosts.noHelperServes(project: "/tmp/rv-lost-owner", scan: .scanned([other], unreadable: 0)))
        #expect(WorkspaceHosts.noHelperServes(project: "/tmp/rv-lost-owner", scan: .scanned([other, here], unreadable: 0)) == false)
        #expect(WorkspaceHosts.noHelperServes(project: "/tmp/rv-lost-owner", scan: .scanned([unknown], unreadable: 0)) == false)
        #expect(WorkspaceHosts.noHelperServes(project: "/tmp/rv-lost-owner", scan: .scanned([], unreadable: 1)) == false)
        #expect(WorkspaceHosts.noHelperServes(project: "/tmp/rv-lost-owner", scan: .unavailable) == false)
    }

    @Test func abandonRefusesLiveOwner() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let logs = RecoveryLogs(tree: tree)
        let opened = try openWorkspace(tree, logs: logs)
        defer { _ = opened.supervisor.close() }
        let running = try launch(opened, script: "printf owned > owned.txt; /bin/sleep 30")
        #expect(waitFor(tree.workspaceURL.appendingPathComponent("owned.txt")))
        let outcome = WorkspaceRecovery.abandon(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime)
        #expect(outcome == .refused(.live))
        let pid = try #require(running.session.child?.pid)
        #expect(kill(pid, 0) == 0)
        #expect(opened.supervisor.snapshot.phase == .active)
    }

    @Test func abandonRefusesUnrelatedMount() throws {
        let tree = try ContainmentTree()
        defer { cleanupVolume(in: tree) }
        let logs = RecoveryLogs(tree: tree)
        let opened = try openWorkspace(tree, logs: logs)
        let device = opened.supervisor.volumeDevice
        opened.supervisor.abandonForCrashSimulation()
        let tampered = tree.rootURL.appendingPathComponent("tampered.jsonl")
        try tamper(logs.life, into: tampered) { object in
            object["volumeDevice"] = 1
            var identity = object["identity"] as? [String: Any] ?? [:]
            identity["volumeDevice"] = 1
            identity["mountSource"] = "/dev/disk-not-rv"
            object["identity"] = identity
        }
        let blocked = WorkspaceRecovery.recover(try workspace(tree), lifecycleLog: tampered, runtimeLog: logs.runtime)
        guard case .blocked(let block) = blocked else {
            Issue.record("unrelated mount must block, got \(blocked)")
            return
        }
        #expect(
            WorkspaceRecovery.abandon(try workspace(tree), lifecycleLog: tampered, runtimeLog: logs.runtime)
                == .refused(.unsafeReason(block.reason))
        )
        #expect(workspacePathIdentity(tree.workspaceURL.path)?.device == device)
    }

    @Test func corruptProcessGroupFailsClosedWithoutTrapping() {
        // The journal is untrusted input: out-of-range and unrepresentable
        // group ids must mark the group malformed, never trap. Passing at
        // all proves the narrowing is failable.
        let id = UUID()
        let poisoned = [
            Int64(Int32.min) - 1,
            Int64(Int32.max) + 1,
            1, 0, -1,
        ].map { group in
            WorkspaceLifecycleRecord(
                kind: .runtimeStarted,
                workspace: id,
                originalPath: "/tmp/ws",
                protectedPath: "/tmp/ws",
                volumeDevice: 1,
                disk: "/dev/disk9",
                runtime: UUID(),
                recordedAt: Date(timeIntervalSince1970: 10),
                processGroup: group,
                processStartSeconds: 1,
                processStartMicroseconds: 1
            )
        }
        let valid = WorkspaceLifecycleRecord(
            kind: .runtimeStarted,
            workspace: id,
            originalPath: "/tmp/ws",
            protectedPath: "/tmp/ws",
            volumeDevice: 1,
            disk: "/dev/disk9",
            runtime: UUID(),
            recordedAt: Date(timeIntervalSince1970: 11),
            processGroup: 4242,
            processStartSeconds: 1,
            processStartMicroseconds: 1
        )
        let reconstructions = WorkspaceRecovery.reconstruct(poisoned + [valid])
        #expect(reconstructions.count == 1)
        #expect(reconstructions.first?.malformedGroup == true)
        #expect(reconstructions.first?.groups.count == 1)
        #expect(reconstructions.first?.groups.first?.pgid.rawValue == 4242)
    }

    @Test func abandonWithoutAWorkspaceRefuses() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let logs = RecoveryLogs(tree: tree)
        let outcome = WorkspaceRecovery.abandon(try workspace(tree), lifecycleLog: logs.life, runtimeLog: logs.runtime)
        #expect(outcome == .refused(.notBlocked))
    }

    @Test func abandonPhaseGateAdmitsOnlyAuthoritativeSavedTrees() {
        typealias Reason = WorkspaceRecoveryBlock.Reason
        #expect(WorkspaceRecovery.abandonPhaseRefusal(.blocked(.publicationConflict)) == nil)
        #expect(WorkspaceRecovery.abandonPhaseRefusal(.blocked(.missingVolume)) == nil)
        #expect(
            WorkspaceRecovery.abandonPhaseRefusal(.blocked(.ambiguousOwnership))
                == .unsafeReason(.ambiguousOwnership)
        )
        #expect(
            WorkspaceRecovery.abandonPhaseRefusal(.blocked(.tornLog))
                == .unsafeReason(.tornLog)
        )
        #expect(
            WorkspaceRecovery.abandonPhaseRefusal(.corrupt) == .unsafeReason(.corrupt)
        )
        #expect(WorkspaceRecovery.abandonPhaseRefusal(.recoverable) == .notBlocked)
        #expect(WorkspaceRecovery.abandonPhaseRefusal(.closed) == .notBlocked)
        // Every other block reason refuses as unsafe, not silent.
        for reason: Reason in [
            .ambiguousSavedTree, .unprovenProcess, .unrelatedMount, .corrupt,
        ] {
            #expect(
                WorkspaceRecovery.abandonPhaseRefusal(.blocked(reason))
                    == .unsafeReason(reason)
            )
        }
    }
}

private struct RecoveryLogs {
    var life: URL
    var runtime: URL

    init(tree: ContainmentTree) {
        life = tree.rootURL.appendingPathComponent("workspace-sessions.jsonl")
        runtime = tree.rootURL.appendingPathComponent("runtime-sessions.jsonl")
    }
}

private struct RecoveryOpen {
    var supervisor: WorkspaceSessionSupervisor
    var runtimeLog: URL
    var lifeLog: URL
}

private func openWorkspace(_ tree: ContainmentTree, logs: RecoveryLogs) throws -> RecoveryOpen {
    let supervisor = try WorkspaceSessionSupervisor.open(
        try workspace(tree),
        lifecycleLog: .file(logs.life),
        runtimeLog: logs.runtime
    ).get()
    return RecoveryOpen(supervisor: supervisor, runtimeLog: logs.runtime, lifeLog: logs.life)
}

private func workspace(_ tree: ContainmentTree) throws -> WorkingDirectory {
    try #require(WorkingDirectory(validating: tree.workspaceURL.path))
}

private func launch(_ opened: RecoveryOpen, script: String) throws -> RunningRuntime {
    try opened.supervisor.launch(
        host: .opencode,
        command: try #require(IsolatedCommand(executable: "/bin/sh", arguments: ["-c", script])),
        plan: compileContainedPlan(workspace: opened.supervisor.snapshot.policyWorkspace),
        io: .discard,
        admission: .failClosed,
        sessionStore: .file(opened.runtimeLog)
    ).get()
}

private func sampleRecord(kind: WorkspaceLifecycleRecord.Kind, id: UUID, path: String, at time: TimeInterval) -> WorkspaceLifecycleRecord {
    WorkspaceLifecycleRecord(
        kind: kind,
        workspace: id,
        originalPath: path,
        protectedPath: path,
        volumeDevice: 1,
        disk: "/dev/disk9",
        runtime: nil,
        recordedAt: Date(timeIntervalSince1970: time)
    )
}

private func createdRecord(_ log: URL, workspace: UUID) throws -> WorkspaceLifecycleRecord {
    try #require(WorkspaceLifecycleLog.records(at: log).first { $0.workspace == workspace && $0.kind == .created })
}

private func ended(_ workspace: UUID, in log: URL) -> Bool {
    WorkspaceLifecycleLog.records(at: log).contains { $0.kind == .runtimeEnded && $0.workspace == workspace }
}

private func savedNames(in tree: ContainmentTree) -> [String] {
    let parent = tree.workspaceURL.deletingLastPathComponent().path
    let names = (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? []
    return names.filter { $0.hasPrefix(".rv-saved-") }
}

private func waitFor(_ url: URL) -> Bool {
    waitUntil(seconds: 20) { FileManager.default.fileExists(atPath: url.path) }
}

private func waitUntil(seconds: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.02)
    }
    return condition()
}

private func succeeded<T>(_ result: Result<T, some Error>) -> Bool {
    if case .success = result { return true }
    return false
}

private func appendRaw(_ text: String, to url: URL) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(text.utf8))
}

private func logSize(_ url: URL) throws -> Int {
    try (FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
}

private extension String {
    func appendingPath(_ name: String) -> String {
        (self as NSString).appendingPathComponent(name)
    }
}

private func tamper(_ source: URL, into destination: URL, _ mutate: (inout [String: Any]) -> Void) throws {
    let text = try String(contentsOf: source, encoding: .utf8)
    var output = Data()
    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
        var object = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        if object["kind"] as? String == "created" {
            mutate(&object)
        }
        output.append(try JSONSerialization.data(withJSONObject: object))
        output.append(UInt8(ascii: "\n"))
    }
    try output.write(to: destination)
}

/// Attach `image` read-only at a test-owned mount point, as the operator's
/// salvage command does, read one file, and detach.
private func salvagedFile(image: String, relative: String, root: URL) -> String? {
    let mount = root.appendingPathComponent("salvage-\(UUID().uuidString)")
    guard (try? FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)) != nil else {
        return nil
    }
    defer { rmdir(mount.path) }
    // hdiutil can take well over runHelper's 5s on a loaded machine.
    func hdiutil(_ arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return }
        process.waitUntilExit()
    }
    hdiutil(["attach", "-readonly", "-nobrowse", "-mountpoint", mount.path, image])
    defer { hdiutil(["detach", "-force", "-quiet", mount.path]) }
    return try? String(contentsOf: mount.appendingPathComponent(relative), encoding: .utf8)
}

private func detach(_ disk: String, mountPoint: String? = nil) {
    // Direct umount first: arbitration-mediated unmounts wedge when
    // diskarbitrationd is unresponsive, after which `hdiutil detach` fails
    // "Resource busy" and the test volume leaks. The bare-disk detach that
    // follows still ejects. The mountpoint is test-owned, so no foreign
    // volume can be unmounted here. Abandoned supervisors keep volume
    // descriptors open in-process, so the plain unmount fails busy and the
    // forced one does the work.
    if let mountPoint {
        runHelper("/sbin/umount", [mountPoint])
        runHelper("/sbin/umount", ["-f", mountPoint])
    }
    runHelper("/usr/bin/hdiutil", ["detach", "-force", "-quiet", disk])
}

private func runHelper(_ executable: String, _ arguments: [String]) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try? process.run()
    let deadline = Date().addingTimeInterval(5)
    while process.isRunning {
        if blockingWorkIsCancelled() || Date() >= deadline {
            process.terminate()
            let killAfter = Date().addingTimeInterval(0.5)
            while process.isRunning, Date() < killAfter {
                Thread.sleep(forTimeInterval: 0.01)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            break
        }
        Thread.sleep(forTimeInterval: 0.02)
    }
    if process.isRunning {
        ParkedDetach.keep(process)
    } else {
        process.waitUntilExit()
    }
}

/// `Process.deinit` calls `waitUntilExit`. A detach still in disk I/O after
/// SIGKILL stays referenced so that deinit cannot pin the caller.
private final class ParkedDetach: Sendable {
    private static let parked = ParkedDetach()
    private let box = Mutex<[Process]>([])

    static func keep(_ process: Process) {
        parked.box.withLock { $0.append(process) }
    }
}

private func cleanupVolume(in tree: ContainmentTree) {
    let logURL = tree.rootURL.appendingPathComponent("workspace-sessions.jsonl")
    if let identity = workspacePathIdentity(tree.workspaceURL.path),
        let log = try? String(contentsOf: logURL, encoding: .utf8)
    {
        for line in log.split(separator: "\n") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                object["kind"] as? String == "created",
                let nested = object["identity"] as? [String: Any],
                let disk = nested["disk"] as? String,
                let recorded = nested["volumeDevice"] as? UInt64,
                identity.device == recorded
            else { continue }
            detach(disk, mountPoint: tree.workspaceURL.path)
        }
    }
    tree.tearDown()
}

private func spawnGroupSleep() throws -> pid_t {
    var attributes: posix_spawnattr_t?
    try #require(posix_spawnattr_init(&attributes) == 0)
    defer { posix_spawnattr_destroy(&attributes) }
    let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
    try #require(posix_spawnattr_setflags(&attributes, flags) == 0)
    try #require(posix_spawnattr_setpgroup(&attributes, 0) == 0)
    let arguments = ["/bin/sleep", "60"]
    let pointers: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
    defer { pointers.forEach { free($0) } }
    var argv = pointers
    argv.append(nil)
    var pid: pid_t = 0
    let spawned = argv.withUnsafeMutableBufferPointer { buffer -> Int32 in
        guard let base = buffer.baseAddress else { return -1 }
        return posix_spawn(&pid, "/bin/sleep", nil, &attributes, base, environ)
    }
    try #require(spawned == 0)
    try #require(pid > 1)
    return pid
}

private func recoveryFrame(
    _ command: String,
    capability: RuntimeCapability,
    claim: RuntimeSessionID
) -> RuntimeActionFrame {
    RuntimeActionFrame(
        version: 1,
        requestID: RuntimeActionRequestID(validating: UUID().uuidString)!,
        capability: capability,
        claimedSession: RuntimeSessionClaim(validating: claim.rawValue.uuidString)!,
        action: .shell(ShellCommand(rawValue: command))
    )
}

@Suite("Workspace lifecycle compaction", .serialized)
struct WorkspaceLifecycleCompactionTests {
    @Test func compactDropsClosedWorkspacesAndKeepsOpenBytes() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let logs = RecoveryLogs(tree: tree)
        let path = tree.workspaceURL.path
        let closedID = UUID()
        let openID = UUID()
        for (index, kind) in [WorkspaceLifecycleRecord.Kind.created, .runtimeStarted, .runtimeEnded, .closed].enumerated() {
            #expect(succeeded(WorkspaceLifecycleLog.append(sampleRecord(kind: kind, id: closedID, path: path, at: TimeInterval(index)), to: logs.life)))
        }
        for (index, kind) in [WorkspaceLifecycleRecord.Kind.created, .runtimeStarted].enumerated() {
            #expect(succeeded(WorkspaceLifecycleLog.append(sampleRecord(kind: kind, id: openID, path: path, at: TimeInterval(10 + index)), to: logs.life)))
        }
        let before = try String(contentsOf: logs.life, encoding: .utf8)
        let openLines = before.split(separator: "\n").filter { $0.contains(openID.uuidString) }
        #expect(openLines.count == 2)
        // What a compaction that died before its rename leaves behind.
        let leftover = logs.life.deletingLastPathComponent()
            .appendingPathComponent(".\(logs.life.lastPathComponent).\(UUID().uuidString)")
        try Data("half".utf8).write(to: leftover)
        let outcome = WorkspaceLifecycleLog.compactIfNeeded(at: logs.life, thresholdBytes: 1)
        #expect(FileManager.default.fileExists(atPath: leftover.path) == false)
        #expect(outcome == .compacted(dropped: 4, kept: 2))
        let after = try String(contentsOf: logs.life, encoding: .utf8)
        #expect(after == openLines.joined(separator: "\n") + "\n")
        let records = WorkspaceLifecycleLog.records(at: logs.life)
        #expect(records.count == 2)
        #expect(records.allSatisfy { $0.workspace == openID })
        // Appends after the rename land on the compacted file.
        #expect(succeeded(WorkspaceLifecycleLog.append(sampleRecord(kind: .closed, id: openID, path: path, at: 20), to: logs.life)))
        #expect(WorkspaceLifecycleLog.records(at: logs.life).count == 3)
    }

    @Test func compactRefusesTornTail() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let logs = RecoveryLogs(tree: tree)
        #expect(succeeded(WorkspaceLifecycleLog.append(sampleRecord(kind: .created, id: UUID(), path: tree.workspaceURL.path, at: 10), to: logs.life)))
        try appendRaw("{\"torn\"", to: logs.life)
        let before = try Data(contentsOf: logs.life)
        #expect(WorkspaceLifecycleLog.compactIfNeeded(at: logs.life, thresholdBytes: 1) == .refusedTorn)
        #expect(try Data(contentsOf: logs.life) == before)
    }

    @Test func compactRefusesInteriorCorruption() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let logs = RecoveryLogs(tree: tree)
        try Data("not json\n".utf8).write(to: logs.life)
        #expect(succeeded(WorkspaceLifecycleLog.append(sampleRecord(kind: .created, id: UUID(), path: tree.workspaceURL.path, at: 10), to: logs.life)))
        let before = try Data(contentsOf: logs.life)
        #expect(WorkspaceLifecycleLog.compactIfNeeded(at: logs.life, thresholdBytes: 1) == .refusedCorrupt)
        #expect(try Data(contentsOf: logs.life) == before)
    }

    @Test func compactSkipsSmallFile() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let logs = RecoveryLogs(tree: tree)
        let id = UUID()
        #expect(succeeded(WorkspaceLifecycleLog.append(sampleRecord(kind: .created, id: id, path: tree.workspaceURL.path, at: 10), to: logs.life)))
        #expect(succeeded(WorkspaceLifecycleLog.append(sampleRecord(kind: .closed, id: id, path: tree.workspaceURL.path, at: 11), to: logs.life)))
        let before = try Data(contentsOf: logs.life)
        #expect(WorkspaceLifecycleLog.compactIfNeeded(at: logs.life) == .skippedSmall)
        #expect(try Data(contentsOf: logs.life) == before)
    }

    @Test func compactSkipsWhenNothingDead() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let logs = RecoveryLogs(tree: tree)
        #expect(succeeded(WorkspaceLifecycleLog.append(sampleRecord(kind: .created, id: UUID(), path: tree.workspaceURL.path, at: 10), to: logs.life)))
        let before = try Data(contentsOf: logs.life)
        #expect(WorkspaceLifecycleLog.compactIfNeeded(at: logs.life, thresholdBytes: 1) == .skippedNothingDead)
        #expect(try Data(contentsOf: logs.life) == before)
    }

    @Test func compactKeepsClosedWorkspaceWithoutCreated() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let logs = RecoveryLogs(tree: tree)
        // Closed with no created: recovery reconstructs this as corrupt, not
        // closed, so compaction must not erase it.
        #expect(succeeded(WorkspaceLifecycleLog.append(sampleRecord(kind: .closed, id: UUID(), path: tree.workspaceURL.path, at: 10), to: logs.life)))
        let before = try Data(contentsOf: logs.life)
        #expect(WorkspaceLifecycleLog.compactIfNeeded(at: logs.life, thresholdBytes: 1) == .skippedNothingDead)
        #expect(try Data(contentsOf: logs.life) == before)
        let assessment = WorkspaceRecovery.assess(try workspace(tree), lifecycleLog: logs.life)
        guard case .blocked(let block) = assessment else {
            Issue.record("closed-without-created must stay visible, got \(assessment)")
            return
        }
        #expect(block.reason == .corrupt)
    }

    @Test func compactKeepsClosedWorkspaceWithSplitPaths() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let logs = RecoveryLogs(tree: tree)
        let id = UUID()
        let other = tree.rootURL.appendingPathComponent("other").path
        #expect(succeeded(WorkspaceLifecycleLog.append(sampleRecord(kind: .created, id: id, path: tree.workspaceURL.path, at: 10), to: logs.life)))
        #expect(succeeded(WorkspaceLifecycleLog.append(sampleRecord(kind: .closed, id: id, path: other, at: 11), to: logs.life)))
        let before = try Data(contentsOf: logs.life)
        #expect(WorkspaceLifecycleLog.compactIfNeeded(at: logs.life, thresholdBytes: 1) == .skippedNothingDead)
        #expect(try Data(contentsOf: logs.life) == before)
    }

    @Test func compactKeepsClosedWorkspaceWithEmptyPaths() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let logs = RecoveryLogs(tree: tree)
        let id = UUID()
        #expect(succeeded(WorkspaceLifecycleLog.append(sampleRecord(kind: .created, id: id, path: "", at: 10), to: logs.life)))
        #expect(succeeded(WorkspaceLifecycleLog.append(sampleRecord(kind: .closed, id: id, path: "", at: 11), to: logs.life)))
        let before = try Data(contentsOf: logs.life)
        #expect(WorkspaceLifecycleLog.compactIfNeeded(at: logs.life, thresholdBytes: 1) == .skippedNothingDead)
        #expect(try Data(contentsOf: logs.life) == before)
    }

    @Test func assessParityAcrossCompaction() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let logs = RecoveryLogs(tree: tree)
        let path = tree.workspaceURL.path
        let other = tree.rootURL.appendingPathComponent("other").path
        let closedID = UUID()
        #expect(succeeded(WorkspaceLifecycleLog.append(sampleRecord(kind: .created, id: closedID, path: other, at: 10), to: logs.life)))
        #expect(succeeded(WorkspaceLifecycleLog.append(sampleRecord(kind: .closed, id: closedID, path: other, at: 11), to: logs.life)))
        let openID = UUID()
        #expect(succeeded(WorkspaceLifecycleLog.append(sampleRecord(kind: .created, id: openID, path: path, at: 12), to: logs.life)))
        let directory = try workspace(tree)
        let beforeAssess = WorkspaceRecovery.assess(directory, lifecycleLog: logs.life)
        #expect(beforeAssess != .clean)
        let beforeCreated = WorkspaceLifecycleLog.records(at: logs.life).last {
            $0.workspace == openID && $0.kind == .created
        }
        #expect(beforeCreated != nil)
        #expect(WorkspaceLifecycleLog.compactIfNeeded(at: logs.life, thresholdBytes: 1) == .compacted(dropped: 2, kept: 1))
        #expect(WorkspaceRecovery.assess(directory, lifecycleLog: logs.life) == beforeAssess)
        #expect(
            WorkspaceLifecycleLog.records(at: logs.life).last {
                $0.workspace == openID && $0.kind == .created
            } == beforeCreated
        )
    }

    @Test func closeCompactsOverThresholdLog() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let logs = RecoveryLogs(tree: tree)
        let template = UUID()
        let fuel = tree.rootURL.appendingPathComponent("fuel").path
        #expect(succeeded(WorkspaceLifecycleLog.append(sampleRecord(kind: .created, id: template, path: fuel, at: 10), to: logs.life)))
        #expect(succeeded(WorkspaceLifecycleLog.append(sampleRecord(kind: .closed, id: template, path: fuel, at: 11), to: logs.life)))
        let templateLines = try String(contentsOf: logs.life, encoding: .utf8).split(separator: "\n")
        #expect(templateLines.count == 2)
        // Fuel until the log is over the threshold: line length depends on
        // tree paths, so a fixed round count could flake on short TMPDIRs.
        var rounds = 0
        while try logSize(logs.life) <= WorkspaceLifecycleLog.compactThresholdBytes, rounds < 20_000 {
            let fresh = UUID().uuidString
            for line in templateLines {
                try appendRaw(line.replacingOccurrences(of: template.uuidString, with: fresh) + "\n", to: logs.life)
            }
            rounds += 1
        }
        #expect(try logSize(logs.life) > WorkspaceLifecycleLog.compactThresholdBytes)
        let opened = try openWorkspace(tree, logs: logs)
        #expect(succeeded(opened.supervisor.close()))
        #expect(try logSize(logs.life) < 100_000)
        #expect(WorkspaceRecovery.assess(try workspace(tree), lifecycleLog: logs.life) == .clean)
    }
}
#endif
