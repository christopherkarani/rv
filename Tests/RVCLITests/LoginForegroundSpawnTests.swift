import Foundation
import Testing
@testable import RVCLI
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A child that gets the terminal must stay in rv's process group, or its
/// first read of the terminal stops it for good.
struct LoginForegroundSpawnTests {
    @Test func theChildStartsInTheFolderAndInRvsOwnProcessGroup() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rv-spawn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let status = LoginForegroundSpawn.run(
            path: "/bin/sh", arguments: ["-c", "ps -o pgid= -p $$ > group; exit 7"], environment: ["PATH": "/usr/bin:/bin"],
            folder: folder.path)
        #expect(status == 7)
        let group = try String(contentsOf: folder.appendingPathComponent("group"), encoding: .utf8)
        #expect(group.trimmingCharacters(in: .whitespacesAndNewlines) == "\(getpgrp())")
    }

    @Test func aFolderThatIsGoneStartsNothing() {
        let status = LoginForegroundSpawn.run(
            path: "/bin/sh", arguments: ["-c", "exit 0"], environment: [:], folder: "/nonexistent/\(UUID().uuidString)")
        #expect(status == nil)
    }
}
