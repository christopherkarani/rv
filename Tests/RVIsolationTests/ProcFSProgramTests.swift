#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@testable import RVIsolation
@testable import RVIsolationCore

/// What rv reads about a running program from `/proc`, for its own holders
/// and for a box's Firecracker.
@Suite("Programs, read from /proc")
struct ProcFSProgramTests {
    @Test func eachArgumentEndsWithANul() {
        #expect(ProcFSParse.arguments(commandLine: Array("rv-microvm\0hold\0--root\0/x y\0".utf8))
            == ["rv-microvm", "hold", "--root", "/x y"])
        // An empty argument is still one; a program can blank its words out.
        #expect(ProcFSParse.arguments(commandLine: Array("a\0\0b\0".utf8)) == ["a", "", "b"])
        #expect(ProcFSParse.arguments(commandLine: Array("a\0b".utf8)) == ["a", "b"])
        #expect(ProcFSParse.arguments(commandLine: []) == [])
    }

    @Test func theKernelsNoteThatAFileIsGoneIsNotInItsPath() {
        #expect(ProcFSParse.executablePath(link: "/opt/rv/rv-microvm (deleted)") == "/opt/rv/rv-microvm")
        #expect(ProcFSParse.executablePath(link: "/opt/rv/rv-microvm") == "/opt/rv/rv-microvm")
    }

    @Test func theBootIsOneWholeNumber() {
        #expect(ProcFSParse.bootedAt(stat: Array("cpu 1 2\nbtime 1766000000\nprocesses 9\n".utf8)) == 1_766_000_000)
        #expect(ProcFSParse.bootedAt(stat: Array("cpu 1 2\nbtimes 5\n".utf8)) == nil)
        #expect(ProcFSParse.bootedAt(stat: Array("btime 5\nbtime 6\n".utf8)) == nil)
        #expect(ProcFSParse.bootedAt(stat: Array("btime -5\n".utf8)) == nil)
    }

    @Test func ownMemoryLeavesMappedFilesOut() {
        func status(_ own: String, _ shared: String) -> UInt64? {
            ProcFSParse.ownMemory(status: Array("VmRSS:\t9999 kB\nRssAnon:\t \(own)\nRssFile:\t 7777 kB\nRssShmem:\t \(shared)\n".utf8))
        }
        #expect(status("1024 kB", "512 kB") == 1536 * 1024)
        #expect(status("1024 kB", "512 MB") == nil)
        #expect(status("\(UInt64.max) kB", "1 kB") == nil)
        #expect(ProcFSParse.ownMemory(status: Array("VmRSS:\t9999 kB\n".utf8)) == nil)
    }

    #if os(Linux)
    /// Runs it and waits until its words are there to read: a start returns
    /// when the new program is loaded, a moment before the kernel notes them.
    static func start(_ process: Process) throws {
        try process.run()
        for _ in 0..<500 where ProcFSProcessTable().program(process.processIdentifier)?.arguments.isEmpty != false {
            usleep(2_000)
        }
    }

    /// A program under the name `rv-microvm` that waits to be ended.
    final class Program {
        let folder: String
        let process = Process()
        var path: String { folder + "/rv-microvm" }

        init(arguments: [String]) throws {
            folder = NSTemporaryDirectory() + "rv-program-\(UUID().uuidString)"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            // A shell reads its first word as a script, so `hold` is one.
            // Copied by another program: a child that another test starts
            // meanwhile would hold the new file open for writing, and Linux
            // runs no such file.
            let copy = try Process.run(
                URL(fileURLWithPath: "/bin/cp"), arguments: ["/bin/bash", folder + "/rv-microvm"])
            copy.waitUntilExit()
            try Data("read -r _\n".utf8).write(to: URL(fileURLWithPath: folder + "/hold"))
            process.executableURL = URL(fileURLWithPath: folder + "/rv-microvm")
            process.currentDirectoryURL = URL(fileURLWithPath: folder)
            process.arguments = arguments
            process.standardInput = Pipe()
            try ProcFSProgramTests.start(process)
        }

        func remove() {
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
            try? FileManager.default.removeItem(atPath: folder)
        }
    }

    @Test func aHolderIsFoundWithItsProjectAndStart() throws {
        let before = UInt64(Date().timeIntervalSince1970)
        let project = "/no/such/project-\(UUID().uuidString)"
        let holder = try Program(arguments: ["hold", "--root", "/r", "--workspace", project, "--memory-mib", "512"])
        defer { holder.remove() }
        let hold = try #require(BoxHelperProbe.vmHolds()?.first { $0.workspace == project })
        #expect(hold.pid == holder.process.processIdentifier)
        #expect(hold.root == "/r" && hold.memoryMiB == 512)
        // The kernel's boot second is rounded, so a start is right to a second or two.
        let started = try #require(hold.startSeconds)
        #expect(started + 2 >= before && started <= UInt64(Date().timeIntervalSince1970) + 2)
        #expect(hold.olderRv == false)
        #expect(hold.empty == nil)
    }

    @Test func aHolderWhoseFileWasReplacedIsAnOlderRv() throws {
        let project = "/no/such/project-\(UUID().uuidString)"
        let holder = try Program(arguments: ["hold", "--workspace", project])
        defer { holder.remove() }
        func isOlder() -> Bool? { BoxHelperProbe.vmHolds()?.first { $0.workspace == project }?.olderRv }
        #expect(isOlder() == false)
        try FileManager.default.removeItem(atPath: holder.path)
        #expect(isOlder() == true)
        try Data("new".utf8).write(to: URL(fileURLWithPath: holder.path))
        #expect(isOlder() == true)
    }

    @Test func anotherProgramWithTheSameWordsIsNoHolder() throws {
        let project = "/no/such/project-\(UUID().uuidString)"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", "read -r _", "rv-microvm", "hold", "--workspace", project]
        process.standardInput = Pipe()
        try Self.start(process)
        defer {
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
        #expect(ProcFSProcessTable().program(process.processIdentifier)?.arguments.last == project)
        #expect(BoxHelperProbe.vmHolds()?.contains { $0.workspace == project } == false)
    }

    @Test func aProcessThatIsGoneSaysNothing() {
        #expect(ProcFSProcessTable().program(pid_t.max) == nil)
        #expect(ProcFSProcessTable().ownMemory(pid_t.max) == nil)
        #expect(ProcFSProcessTable().ownMemory(getpid()) ?? 0 > 0)
    }
    #endif
}
