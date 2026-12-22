#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import RVIsolation

/// A workspace host killed mid-start: after it hid the project and mounted
/// its image, before it journaled `.created`. No cleanup ran and no session
/// record exists, so only the orphan marker says where the project went.
@Suite("Host killed mid-start", .serialized)
struct HostKilledMidStartTests {
    /// Establish, then drop the boundary without closing it: what the kernel
    /// leaves when the host dies (its descriptors close, the mount stays).
    private static func establishAndDie(at path: String) throws -> String {
        let boundary = try establishWorkspaceInodeBoundary(at: path).get()
        return boundary.savedPath
    }

    @Test func nextStartDetachesTheStrandedMountAndPutsTheProjectBack() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let ws = tree.workspaceURL
        try Data("work\n".utf8).write(to: ws.appendingPathComponent("file.txt"))

        let savedPath = try Self.establishAndDie(at: ws.path)

        let image = try #require(ContainmentTree.attachedWorkspaceImages(under: tree.rootURL.path).first)
        defer { unlink(image.imagePath) }
        let marker = orphanMarkerPath(forSaved: savedPath)
        #expect(FileManager.default.fileExists(atPath: marker), "the marker must exist before .created")
        #expect(orphanMarkerClaims(imagePath: image.imagePath, workspacePath: ws.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: savedPath) == ["file.txt"])

        #expect(recoverOrphanedSavedTree(at: ws.path) == .restored)

        #expect(ContainmentTree.attachedWorkspaceImages(under: tree.rootURL.path).isEmpty)
        #expect(try String(contentsOf: ws.appendingPathComponent("file.txt"), encoding: .utf8) == "work\n")
        #expect(FileManager.default.fileExists(atPath: savedPath) == false)
        #expect(FileManager.default.fileExists(atPath: marker) == false)
        #expect(FileManager.default.fileExists(atPath: image.imagePath), "the image file is kept")
    }
}

@Suite struct OrphanMarkerTests {
    private struct Parent {
        let root: URL
        let workspace: URL
        let saved: URL

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("rv-orphan-\(UUID().uuidString)", isDirectory: true)
            workspace = root.appendingPathComponent("project", isDirectory: true)
            saved = root.appendingPathComponent(".rv-saved-ABCDEF012345", isDirectory: true)
            try FileManager.default.createDirectory(at: saved, withIntermediateDirectories: true)
            try Data("work".utf8).write(to: saved.appendingPathComponent("file.txt"))
            #expect(writeOrphanMarker(savedPath: saved.path, workspacePath: workspace.path))
        }

        var marker: String { orphanMarkerPath(forSaved: saved.path) }
    }

    /// The workspace name is a mount (non-empty): only the marker's own
    /// image is detached, then the tree goes back.
    @Test func occupiedWorkspaceIsDetachedByTheMarkersToken() throws {
        let parent = try Parent()
        defer { try? FileManager.default.removeItem(at: parent.root) }
        let stray = parent.workspace.appendingPathComponent(".build")
        try FileManager.default.createDirectory(at: stray, withIntermediateDirectories: true)
        var detached: [String] = []
        let outcome = recoverOrphanedSavedTree(at: parent.workspace.path) { path, token in
            detached.append(token)
            try? FileManager.default.removeItem(atPath: (path as NSString).appendingPathComponent(".build"))
            return true
        }
        #expect(outcome == .restored)
        #expect(detached == ["ABCDEF012345"])
        #expect(FileManager.default.fileExists(atPath: parent.workspace.appendingPathComponent("file.txt").path))
        #expect(FileManager.default.fileExists(atPath: parent.marker) == false)
    }

    /// A host killed after the mount and before the copy: the volume is
    /// empty, and still a mount.
    @Test func anEmptyMountIsDetachedToo() throws {
        let parent = try Parent()
        defer { try? FileManager.default.removeItem(at: parent.root) }
        try FileManager.default.createDirectory(at: parent.workspace, withIntermediateDirectories: true)
        var mounted = true
        var reasons: [OrphanedSavedBlock] = []
        #expect(recoverOrphanedSavedTree(
            at: parent.workspace.path, detachMarkedMount: { _, _ in false }, isMounted: { _ in mounted },
            blocked: { reasons.append($0) }) == .blocked)
        #expect(reasons == [.stillMounted])
        #expect(FileManager.default.fileExists(atPath: parent.saved.path))
        let detach: (String, String) -> Bool = { _, token in
            mounted = false
            return token == "ABCDEF012345"
        }
        #expect(recoverOrphanedSavedTree(
            at: parent.workspace.path, detachMarkedMount: detach, isMounted: { _ in mounted }) == .restored)
        #expect(FileManager.default.fileExists(atPath: parent.workspace.appendingPathComponent("file.txt").path))
    }

    /// Something else holds the name: never clobbered.
    @Test func foreignContentsBlockRecovery() throws {
        let parent = try Parent()
        defer { try? FileManager.default.removeItem(at: parent.root) }
        try FileManager.default.createDirectory(at: parent.workspace, withIntermediateDirectories: true)
        try Data("theirs".utf8).write(to: parent.workspace.appendingPathComponent("other.txt"))
        #expect(recoverOrphanedSavedTree(at: parent.workspace.path) { _, _ in false } == .blocked)
        #expect(FileManager.default.fileExists(atPath: parent.saved.path))
        #expect(FileManager.default.fileExists(atPath: parent.marker))
    }

    /// A marker whose saved tree is gone (journal recovery already put it
    /// back) is stale: retired, and it blocks nothing.
    @Test func staleMarkerIsRetired() throws {
        let parent = try Parent()
        defer { try? FileManager.default.removeItem(at: parent.root) }
        try FileManager.default.moveItem(at: parent.saved, to: parent.workspace)
        #expect(recoverOrphanedSavedTree(at: parent.workspace.path) { _, _ in false } == .none)
        #expect(FileManager.default.fileExists(atPath: parent.marker) == false)
    }

    @Test func markerClaimsOnlyItsOwnImageAndWorkspace() throws {
        let parent = try Parent()
        defer { try? FileManager.default.removeItem(at: parent.root) }
        let own = "/rv/boxes/rv-inode-ABCDEF012345.sparseimage"
        #expect(orphanMarkerClaims(imagePath: own, workspacePath: parent.workspace.path))
        #expect(orphanMarkerClaims(imagePath: "/rv/boxes/rv-inode-000000000000.sparseimage",
                                   workspacePath: parent.workspace.path) == false)
        #expect(orphanMarkerClaims(imagePath: own, workspacePath: parent.root.appendingPathComponent("x").path) == false)
        #expect(orphanMarkerClaims(imagePath: "/rv/boxes/other.dmg", workspacePath: parent.workspace.path) == false)
    }

    @Test func imageTokenAndWholeDisk() {
        #expect(workspaceImageToken("/a/rv-inode-3C39187FCE56.sparseimage") == "3C39187FCE56")
        #expect(workspaceImageToken("/a/rv-rejected-3C39187FCE56.sparseimage") == nil)
        #expect(wholeDisk("/dev/disk20s2") == "/dev/disk20")
        #expect(wholeDisk("/dev/disk20") == "/dev/disk20")
    }
}

/// The disk-scan side: which stranded images hide a folder.
@Suite struct StrandedMountScanTests {
    private static let hidden = AttachedWorkspaceImage(
        imagePath: "/rv/boxes/rv-inode-3C39187FCE56.sparseimage", device: "/dev/disk20s2",
        mountPoint: "/Users/me/CodingProjects/rv")
    private static let unmounted = AttachedWorkspaceImage(
        imagePath: "/rv/boxes/rv-inode-51D2E9474AB1.sparseimage", device: "/dev/disk6", mountPoint: nil)
    private static let orphanedSession = AttachedWorkspaceImage(
        imagePath: "/rv/boxes/rv-inode-CACFA7AD2031.sparseimage", device: "/dev/disk21s2",
        mountPoint: "/Users/me/rv_test")

    @Test func onlyMountsNoSessionNamesHideAFolder() {
        let disk = WorkspaceDiskLeftovers(
            attachedCount: 3,
            stranded: [Self.orphanedSession, Self.hidden, Self.unmounted],
            retained: [Self.orphanedSession],
            detachedImageFiles: [],
            attachedKnown: true
        )
        #expect(disk.strandedMounts == [Self.hidden])
        #expect(disk.strandedMount(over: "/Users/me/CodingProjects/rv") == Self.hidden)
        #expect(disk.strandedMount(over: "/Users/me/CodingProjects/rv/") == Self.hidden)
        #expect(disk.strandedMount(over: "/Users/me/rv_test") == nil)
        let mount = WorkspaceHosts.strandedMount(over: "/Users/me/CodingProjects/rv", disk: disk)
        #expect(mount == StrandedProjectMount(image: Self.hidden, restoresOnStart: false))
    }

    /// The scan classifies an image over a never-journaled project as
    /// stranded and detachable: no live host, no record.
    @Test func imageOverAnUnjournaledProjectIsStranded() {
        let disk = WorkspaceHosts.diskLeftovers(
            images: [Self.hidden],
            temporaryDirectory: "/tmp",
            temporaryFiles: [],
            inspect: { _ in .absent }
        )
        #expect(disk.strandedMounts == [Self.hidden])
    }
}
#endif
