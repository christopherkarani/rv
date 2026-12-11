#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import RVIsolation

@Suite struct WorkspaceSweepDecisionTests {
    @Test func aDeadHostsProjectIsPutBackOnlyWhenNoOneIsInside() {
        #expect(WorkspaceHosts.sweepDecision(.orphanedSession, use: .idle) == .recoverSession)
        #expect(WorkspaceHosts.sweepDecision(.orphanedSession, use: .notMounted) == .recoverSession)
        #expect(WorkspaceHosts.sweepDecision(.markedMount, use: .idle) == .restoreMarked)
        #expect(WorkspaceHosts.sweepDecision(.orphanedSession, use: .inUse([42])) == .skipInUse)
        #expect(WorkspaceHosts.sweepDecision(.markedMount, use: .inUse([42])) == .skipInUse)
    }

    @Test func unreadableUsersCountAsInUse() {
        #expect(WorkspaceHosts.sweepDecision(.orphanedSession, use: .unknown) == .skipInUse)
        #expect(WorkspaceHosts.sweepDecision(.markedMount, use: .unknown) == .skipInUse)
    }

    @Test func aMountNothingRecordsIsNeverTouched() {
        for use in [WorkspaceMountUse.idle, .notMounted, .inUse([1]), .unknown] {
            #expect(WorkspaceHosts.sweepDecision(.unclaimedMount, use: use) == .leave)
        }
        #expect(WorkspaceHosts.sweepDecision(.markedMount, use: .notMounted) == .leave)
    }

    @Test func sweepReportsWhatItDidPerProject() {
        let candidates = [
            WorkspaceSweepCandidate(project: "/a", kind: .orphanedSession),
            WorkspaceSweepCandidate(project: "/b", kind: .markedMount),
            WorkspaceSweepCandidate(project: "/c", kind: .markedMount),
            WorkspaceSweepCandidate(project: "/d", kind: .unclaimedMount),
            WorkspaceSweepCandidate(project: "/e", kind: .orphanedSession),
        ]
        var touched: [String] = []
        let report = WorkspaceHosts.sweep(
            candidates,
            use: { $0 == "/c" ? .inUse([7]) : .idle },
            recoverSession: { touched.append($0); return $0 == "/a" },
            restoreMarked: { touched.append($0); return true }
        )
        #expect(report.restored == ["/a", "/b"])
        #expect(report.failed == ["/e"])
        #expect(report.inUse == ["/c"])
        #expect(report.unclaimed == ["/d"])
        #expect(touched == ["/a", "/b", "/e"], "in-use and unclaimed projects are never handed to a restore")
    }
}

/// A host killed mid-start leaves its image over the project. The sweep
/// puts the project back, but never while a process stands in the volume.
@Suite("Sweep of a host killed mid-start", .serialized)
struct WorkspaceStrandedSweepDiskTests {
    private static func strand(_ tree: ContainmentTree) throws -> (saved: String, image: AttachedWorkspaceImage) {
        let ws = tree.workspaceURL
        try Data("work\n".utf8).write(to: ws.appendingPathComponent("file.txt"))
        let saved = try establishWorkspaceInodeBoundary(at: ws.path).get().savedPath
        let image = try #require(ContainmentTree.attachedWorkspaceImages(under: tree.rootURL.path).first)
        return (saved, image)
    }

    private static func sweep(_ project: String, gates: URL) -> WorkspaceSweepReport {
        WorkspaceHosts.sweep(
            [WorkspaceSweepCandidate(project: project, kind: .markedMount)],
            use: WorkspaceHosts.mountUse,
            recoverSession: { _ in false },
            restoreMarked: { WorkspaceHosts.restoreMarkedMount($0, gateDirectory: gates) }
        )
    }

    @Test func sweepPutsTheProjectBack() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let ws = tree.workspaceURL.path
        let (saved, image) = try Self.strand(tree)
        defer { unlink(image.imagePath) }
        #expect(WorkspaceHosts.rvMountPoints().contains(resolvedMountPath(ws)))
        #expect(WorkspaceHosts.mountUse(ws) == .idle)

        let report = Self.sweep(ws, gates: tree.rootURL.appendingPathComponent("gates"))

        #expect(report.restored == [ws])
        #expect(ContainmentTree.attachedWorkspaceImages(under: tree.rootURL.path).isEmpty)
        #expect(try String(contentsOfFile: ws + "/file.txt", encoding: .utf8) == "work\n")
        #expect(FileManager.default.fileExists(atPath: saved) == false)
    }

    @Test func sweepLeavesAVolumeSomeoneIsStandingIn() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let ws = tree.workspaceURL.path
        let (saved, image) = try Self.strand(tree)
        defer { unlink(image.imagePath) }
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sleep")
        shell.arguments = ["60"]
        shell.currentDirectoryURL = URL(fileURLWithPath: ws)
        try shell.run()
        defer { if shell.isRunning { shell.terminate(); shell.waitUntilExit() } }
        let gates = tree.rootURL.appendingPathComponent("gates")

        #expect(WorkspaceHosts.mountUse(ws) == .inUse([shell.processIdentifier]))
        let held = Self.sweep(ws, gates: gates)
        #expect(held.inUse == [ws])
        #expect(held.restored.isEmpty)
        #expect(ContainmentTree.attachedWorkspaceImages(under: tree.rootURL.path).count == 1)
        #expect(FileManager.default.fileExists(atPath: saved))

        shell.terminate()
        shell.waitUntilExit()
        #expect(Self.sweep(ws, gates: gates).restored == [ws])
        #expect(try String(contentsOfFile: ws + "/file.txt", encoding: .utf8) == "work\n")
    }

    @Test func sweepWaitsForAHostStillHoldingTheStartGate() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let ws = tree.workspaceURL.path
        let (_, image) = try Self.strand(tree)
        defer { unlink(image.imagePath) }
        let gates = tree.rootURL.appendingPathComponent("gates")
        let gate = WorkspaceOwnerLock.gatePath(directory: gates, canonicalProject: ws)
        guard case .acquired(let starting) = WorkspaceOwnerLock.acquire(path: gate, create: true) else {
            Issue.record("could not take the start gate")
            return
        }

        #expect(WorkspaceHosts.restoreMarkedMount(ws, gateDirectory: gates) == false)
        #expect(ContainmentTree.attachedWorkspaceImages(under: tree.rootURL.path).count == 1)

        starting.release()
        #expect(WorkspaceHosts.restoreMarkedMount(ws, gateDirectory: gates))
    }
}
#endif
