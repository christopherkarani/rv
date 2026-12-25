#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@testable import RVIsolation
@testable import RVIsolationCore

/// `proc_listchildpids` and `proc_listpgrppids` return a pid count, not a
/// byte count. Dividing by four dropped every list shorter than four pids.
@Suite("ListedPIDs", .serialized)
struct ListedPIDsTests {
    /// More pids than the first buffer holds: the kernel fills what fits
    /// and gives no other sign.
    @Test(arguments: [3, 512, 1_500]) func everyPidIsListed(_ count: Int) {
        let listed = listedPIDs(
            { _, buffer, size in
                let fits = min(count, Int(size) / MemoryLayout<Int32>.size)
                for index in 0..<fits {
                    buffer?.storeBytes(of: Int32(index + 2), toByteOffset: index * MemoryLayout<Int32>.size, as: Int32.self)
                }
                return Int32(fits)
            }, 7)
        #expect(listed == (0..<count).map { pid_t($0 + 2) })
    }

    #if os(macOS)
    @Test func aSingleChildIsListed() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["5"]
        try child.run()
        defer {
            child.terminate()
            child.waitUntilExit()
        }
        #expect(listedPIDs(proc_listchildpids, getpid()).contains(child.processIdentifier))
    }

    @Test func theCallerIsListedInItsOwnGroup() {
        #expect(listedPIDs(proc_listpgrppids, getpgrp()).contains(getpid()))
    }
    #endif
}
