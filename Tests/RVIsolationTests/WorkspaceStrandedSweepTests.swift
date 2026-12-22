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
///
/// The project is named as rvd finds it, from the kernel's mount table
/// (`/private/tmp/…`), while establish was given `/tmp/…` and wrote that
/// into its marker: the two must still match.
@Suite("Sweep of a host killed mid-start", .serialized)
struct WorkspaceStrandedSweepDiskTests {
    private struct Stranded {
        var saved: String
        var image: AttachedWorkspaceImage
        /// The mount point as the kernel reports it.
        var project: String
    }

    private static func strand(_ tree: ContainmentTree) throws -> Stranded {
        let ws = tree.workspaceURL
        try Data("work\n".utf8).write(to: ws.appendingPathComponent("file.txt"))
        let saved = try establishWorkspaceInodeBoundary(at: ws.path).get().savedPath
        let image = try #require(ContainmentTree.attachedWorkspaceImages(under: tree.rootURL.path).first)
        let root = resolvedMountPath(tree.rootURL.path)
        let project = try #require(WorkspaceHosts.rvMountPoints().first { $0.hasPrefix(root + "/") })
        return Stranded(saved: saved, image: image, project: project)
    }

    private static func sweep(_ project: String, gates: URL) -> WorkspaceSweepReport {
        WorkspaceHosts.sweep(
            [WorkspaceSweepCandidate(project: project, kind: .markedMount)],
            use: WorkspaceHosts.mountUse,
            recoverSession: { _ in false },
            restoreMarked: { WorkspaceHosts.restoreMarkedMount($0, gateDirectory: gates) }
        )
    }

    @Test func markerWrittenForTmpClaimsTheKernelsPrivateTmpMount() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let stranded = try Self.strand(tree)
        defer { unlink(stranded.image.imagePath) }
        #expect(tree.workspaceURL.path.hasPrefix("/tmp/"))
        #expect(stranded.project.hasPrefix("/private/tmp/"))

        #expect(orphanMarkerClaims(imagePath: stranded.image.imagePath, workspacePath: stranded.project))
        #expect(WorkspaceHosts.restoreMarkedMount(stranded.project, gateDirectory: tree.rootURL.appendingPathComponent("gates")))
    }

    /// rvd's own scan (mount table, `hdiutil info`, marker check) finds the
    /// volume as one it may restore, not as one it must leave alone.
    @Test func rvdsScanClassifiesItAsMarked() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let stranded = try Self.strand(tree)
        defer { unlink(stranded.image.imagePath) }
        let emptyJournal = tree.rootURL.appendingPathComponent("config", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyJournal, withIntermediateDirectories: true)

        let found = WorkspaceHosts.strandedCandidates(configurationDirectory: emptyJournal)
            .filter { $0.project == stranded.project }

        #expect(found == [WorkspaceSweepCandidate(project: stranded.project, kind: .markedMount)])
    }

    @Test func sweepPutsTheProjectBack() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let ws = tree.workspaceURL.path
        let stranded = try Self.strand(tree)
        defer { unlink(stranded.image.imagePath) }
        #expect(WorkspaceHosts.mountUse(stranded.project) == .idle)

        let report = Self.sweep(stranded.project, gates: tree.rootURL.appendingPathComponent("gates"))

        #expect(report.restored == [stranded.project])
        #expect(ContainmentTree.attachedWorkspaceImages(under: tree.rootURL.path).isEmpty)
        #expect(try String(contentsOfFile: ws + "/file.txt", encoding: .utf8) == "work\n")
        #expect(FileManager.default.fileExists(atPath: stranded.saved) == false)
    }

    /// 22 Dec 2026: rvd retried one of these every minute for six hours.
    @Test func sweepPutsTheProjectBackFromAnEmptyVolume() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let ws = tree.workspaceURL.path
        let stranded = try Self.strand(tree)
        defer { unlink(stranded.image.imagePath) }
        for name in try FileManager.default.contentsOfDirectory(atPath: ws) {
            try FileManager.default.removeItem(atPath: ws + "/" + name)
        }

        let report = Self.sweep(stranded.project, gates: tree.rootURL.appendingPathComponent("gates"))

        #expect(report.restored == [stranded.project])
        #expect(try String(contentsOfFile: ws + "/file.txt", encoding: .utf8) == "work\n")
    }

    @Test func sweepLeavesAVolumeSomeoneIsStandingIn() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let ws = tree.workspaceURL.path
        let stranded = try Self.strand(tree)
        defer { unlink(stranded.image.imagePath) }
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sleep")
        shell.arguments = ["60"]
        shell.currentDirectoryURL = URL(fileURLWithPath: ws)
        try shell.run()
        defer { if shell.isRunning { shell.terminate(); shell.waitUntilExit() } }
        let gates = tree.rootURL.appendingPathComponent("gates")

        #expect(WorkspaceHosts.mountUse(stranded.project) == .inUse([shell.processIdentifier]))
        let held = Self.sweep(stranded.project, gates: gates)
        #expect(held.inUse == [stranded.project])
        #expect(held.restored.isEmpty)
        #expect(ContainmentTree.attachedWorkspaceImages(under: tree.rootURL.path).count == 1)
        #expect(FileManager.default.fileExists(atPath: stranded.saved))

        shell.terminate()
        shell.waitUntilExit()
        #expect(Self.sweep(stranded.project, gates: gates).restored == [stranded.project])
        #expect(try String(contentsOfFile: ws + "/file.txt", encoding: .utf8) == "work\n")
    }

    @Test func sweepWaitsForAHostStillHoldingTheStartGate() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let stranded = try Self.strand(tree)
        defer { unlink(stranded.image.imagePath) }
        let gates = tree.rootURL.appendingPathComponent("gates")
        let gate = WorkspaceOwnerLock.gatePath(directory: gates, canonicalProject: stranded.project)
        guard case .acquired(let starting) = WorkspaceOwnerLock.acquire(path: gate, create: true) else {
            Issue.record("could not take the start gate")
            return
        }

        #expect(WorkspaceHosts.restoreMarkedMount(stranded.project, gateDirectory: gates) == false)
        #expect(ContainmentTree.attachedWorkspaceImages(under: tree.rootURL.path).count == 1)

        starting.release()
        #expect(WorkspaceHosts.restoreMarkedMount(stranded.project, gateDirectory: gates))
    }
}
#endif
