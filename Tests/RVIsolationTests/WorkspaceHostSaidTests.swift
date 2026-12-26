#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVIsolationCore
import Testing
@testable import RVIsolation

/// 22 Dec 2026: "The box helper quit while the box was starting" with no
/// reason, because the host's stderr went to /dev/null. Its last words
/// are now kept in a file nobody else can see, and read back once.
@Suite("A box helper that quits early says why")
struct WorkspaceHostSaidTests {
    @Test("the last lines a host wrote come back once, as one line, and leave nothing on disk")
    func lastWordsComeBackOnce() throws {
        let file = try #require(WorkspaceHostSaid.open())
        let text = "starting\nworkspace host failed: apply(workspaceInodeBoundaryFailed)\n\n"
        _ = text.utf8CString.withUnsafeBufferPointer { write(file.descriptor.raw, $0.baseAddress, $0.count - 1) }
        let pid = pid_t(Int32.max - 7)
        WorkspaceHostSaid.keep(file, for: pid)
        #expect(WorkspaceHostSaid.take(pid) == "starting · workspace host failed: apply(workspaceInodeBoundaryFailed)")
        #expect(WorkspaceHostSaid.take(pid) == nil)
        let left = try FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory())
        #expect(left.contains { $0.hasPrefix("rv-host-said-") } == false)
    }

    @Test("a host that wrote nothing, or one this process never started, says nothing")
    func silence() throws {
        let file = try #require(WorkspaceHostSaid.open())
        let pid = pid_t(Int32.max - 8)
        WorkspaceHostSaid.keep(file, for: pid)
        #expect(WorkspaceHostSaid.take(pid) == nil)
        #expect(WorkspaceHostSaid.take(pid_t(Int32.max - 9)) == nil)
        #expect(WorkspaceHostSaid.lastWords(Array("a\nb\nc\nd\n".utf8)) == "b · c · d")
    }
}

/// The step that failed rides beside `workspaceInodeBoundaryFailed`.
@Suite("A folder disk that fails says which step")
struct WorkspaceBoundaryFaultTests {
    @Test("the first noted step wins, and a note outside a recording goes nowhere")
    func firstStepWins() {
        WorkspaceBoundaryFaults.note(.moveAside)
        let (value, fault) = WorkspaceBoundaryFaults.recording { () -> Int in
            WorkspaceBoundaryFaults.note(.createImage, timedOut: true)
            WorkspaceBoundaryFaults.note(.checkDisk)
            return 7
        }
        #expect(value == 7)
        #expect(fault == WorkspaceBoundaryFault(step: .createImage, timedOut: true))
        #expect(fault?.description == "hdiutil create timed out")
        #expect(WorkspaceBoundaryFaults.recording { 0 }.1 == nil)
        #expect(WorkspaceBoundaryFault(step: .moveAside, timedOut: false).description == "move the folder aside failed")
    }
}
