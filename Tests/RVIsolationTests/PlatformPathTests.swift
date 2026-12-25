#if os(Linux)
import Foundation
import Glibc
import RVIsolationCore
import Testing
@testable import RVIsolation

/// Against the kernel this runs on.
@Suite("What Linux says of a path")
struct PlatformPathTests {
    @Test func aPathIsOnTheMountThatHoldsIt() throws {
        let proc = try #require(PlatformPath.mount("/proc/self/status"))
        #expect(proc.source == "proc" && proc.point == "/proc")
        let root = try #require(PlatformPath.mount("/"))
        #expect(root.point == "/" && root.source.isEmpty == false)
        #expect(PlatformPath.mount("/no/such/path") == nil)
        #expect(workspaceMountSource("/proc/self") == "proc")
        #expect(workspaceMountFacts("/no/such/path") == nil)
    }

    @Test func aFolderMadeAgainHasAnotherCreationTime() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rv-made-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let first = try #require(PlatformPath.created(folder.path))
        #expect(try #require(PlatformPath.created(folder.path)) == first)
        // Filling it changes its other times, not this one.
        try Data("x".utf8).write(to: folder.appendingPathComponent("file"))
        #expect(try #require(PlatformPath.created(folder.path)) == first)
        try FileManager.default.removeItem(at: folder)
        // File systems keep this time to a few milliseconds.
        usleep(20_000)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        #expect(try #require(PlatformPath.created(folder.path)) != first)
        #expect(PlatformPath.created("/no/such/path") == nil)
    }
}

@Suite("Workspace host's peers on Linux")
struct WorkspaceHostPeerLinuxTests {
    /// rv cannot yet tell its own programs apart there, so this very
    /// process, the same user's, is refused too.
    @Test func noOneIsLetIn() throws {
        var ends: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &ends) == 0)
        defer { ends.forEach { close($0) } }
        #expect(WorkspaceHostPeer.evidence(ends[0]) == nil)
    }
}
#endif
