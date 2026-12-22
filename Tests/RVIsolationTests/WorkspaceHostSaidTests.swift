#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@testable import RVIsolation

/// 22 Dec 2026: "The box helper quit while the box was starting" with no
/// reason, because the host's stderr went to /dev/null. Its last words
/// are now kept in a file nobody else can see, and read back once.
@Suite("A box helper that quits early says why")
struct WorkspaceHostSaidTests {
    @Test("the last lines a host wrote come back once, as one line, and leave nothing on disk")
    func lastWordsComeBackOnce() throws {
        let fd = try #require(WorkspaceHostSaid.open())
        let text = "starting\nworkspace host failed: apply(workspaceInodeBoundaryFailed)\n\n"
        _ = text.utf8CString.withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count - 1) }
        let pid = pid_t(Int32.max - 7)
        WorkspaceHostSaid.keep(fd, for: pid)
        #expect(WorkspaceHostSaid.take(pid) == "starting · workspace host failed: apply(workspaceInodeBoundaryFailed)")
        #expect(WorkspaceHostSaid.take(pid) == nil)
        let left = try FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory())
        #expect(left.contains { $0.hasPrefix("rv-host-said-") } == false)
    }

    @Test("a host that wrote nothing, or one this process never started, says nothing")
    func silence() throws {
        let fd = try #require(WorkspaceHostSaid.open())
        let pid = pid_t(Int32.max - 8)
        WorkspaceHostSaid.keep(fd, for: pid)
        #expect(WorkspaceHostSaid.take(pid) == nil)
        #expect(WorkspaceHostSaid.take(pid_t(Int32.max - 9)) == nil)
        #expect(WorkspaceHostSaid.lastWords(Array("a\nb\nc\nd\n".utf8)) == "b · c · d")
    }
}
