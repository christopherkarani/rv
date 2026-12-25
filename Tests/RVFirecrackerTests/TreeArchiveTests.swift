import Foundation
import Glibc
import Testing
@testable import RVFirecracker

/// What the guest's `tar` makes of a folder, checked with this host's.
@Suite("Project folder as a tar stream", .timeLimit(.minutes(2)))
struct TreeArchiveTests {
    /// A folder to send, and one it is unpacked into.
    private final class Folders {
        let source: String
        let copy: String
        private let parent: String

        init() throws {
            parent = FileManager.default.temporaryDirectory.appendingPathComponent("rvtar-\(UUID().uuidString)").path
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
            source = parent + "/source"
            copy = parent + "/copy"
            for folder in [source, copy] { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false) }
        }

        deinit { try? FileManager.default.removeItem(atPath: parent) }

        func write(_ name: String, _ bytes: [UInt8] = Array("text\n".utf8), mode: mode_t = 0o644) throws {
            let path = "\(source)/\(name)"
            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try #require(FileManager.default.createFile(atPath: path, contents: Data(bytes)))
            try #require(chmod(path, mode) == 0)
        }

        /// Sends the source through this host's `tar`.
        func send(skipsBuildFolders: Bool = false) async throws {
            let archive = try TreeArchive(source, skipsBuildFolders: skipsBuildFolders)
            var bytes = Data()
            while let chunk = await archive.next() { bytes.append(chunk) }
            #expect(await archive.failure == nil)
            #expect(bytes.count % 512 == 0)
            let file = parent + "/tar"
            try bytes.write(to: URL(fileURLWithPath: file))
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/bin/tar")
            tar.arguments = ["-x", "-p", "--no-same-owner", "-f", file, "-C", copy]
            let errors = Pipe()
            tar.standardError = errors
            try tar.run()
            // One file here is older than 1970, which `tar` keeps and remarks on.
            let said = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .split(separator: "\n").filter { $0.contains("implausibly old time stamp") == false }
            tar.waitUntilExit()
            #expect(tar.terminationStatus == 0 && said.isEmpty, "\(said)")
        }

        func names(in folder: String) throws -> Set<String> {
            Set(try FileManager.default.subpathsOfDirectory(atPath: folder))
        }

        func info(_ path: String) throws -> stat {
            var info = stat()
            try #require(lstat(path, &info) == 0, "\(path)")
            return info
        }
    }

    @Test("names, bytes, modes and times arrive as they were")
    func roundTrip() async throws {
        let folders = try Folders()
        let deep = (0..<12).map { "a-long-folder-name-\($0)" }.joined(separator: "/")
        let names = [
            ".env", "-rf", "with space", "line\nbreak", "tab\there", "back\\slash", "ünïcode-名前", "empty/.keep",
            String(repeating: "x", count: 255), String(repeating: "y", count: 100), String(repeating: "z", count: 99),
            "\(deep)/file",
        ]
        for name in names { try folders.write(name, Array(name.utf8)) }
        // Around a tar block, and past one read.
        for size in [0, 511, 512, 513, 262_144, 700_001] {
            try folders.write("sizes/\(size)", (0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        }
        try folders.write("modes/secret", mode: 0o600)
        try folders.write("modes/tool", mode: 0o755)
        try folders.write("modes/frozen", mode: 0o444)
        for (name, seconds) in [("sizes/0", 0), ("sizes/511", 1_700_000_000), ("sizes/512", -86_400)] {
            var times = [timespec(tv_sec: seconds, tv_nsec: 0), timespec(tv_sec: seconds, tv_nsec: 0)]
            #expect(utimensat(AT_FDCWD, "\(folders.source)/\(name)", &times, 0) == 0)
        }
        try #require(chmod("\(folders.source)/modes", 0o555) == 0)
        defer { for root in [folders.source, folders.copy] { chmod("\(root)/modes", 0o755) } }

        try await folders.send()

        let sent = try folders.names(in: folders.source)
        #expect(try folders.names(in: folders.copy) == sent)
        #expect(sent.count > names.count)
        for name in sent {
            let before = try folders.info("\(folders.source)/\(name)")
            let after = try folders.info("\(folders.copy)/\(name)")
            #expect(after.st_mode == before.st_mode, "\(name)")
            #expect(after.st_mtim.tv_sec == before.st_mtim.tv_sec, "\(name)")
            guard before.st_mode & S_IFMT == S_IFREG else { continue }
            #expect(
                FileManager.default.contents(atPath: "\(folders.copy)/\(name)")
                    == FileManager.default.contents(atPath: "\(folders.source)/\(name)"), "\(name)")
        }
    }

    @Test("a name that is not text arrives byte for byte")
    func rawName() async throws {
        let folders = try Folders()
        let name: [CChar] = Array("\(folders.source)/caf".utf8CString).dropLast() + [CChar(bitPattern: 0xe9), 0]
        let fd = open(name, O_CREAT | O_WRONLY, 0o644)
        try #require(fd >= 0)
        close(fd)
        try await folders.send()
        let copy: [CChar] = Array("\(folders.copy)/caf".utf8CString).dropLast() + [CChar(bitPattern: 0xe9), 0]
        #expect(access(copy, F_OK) == 0)
    }

    @Test("links arrive as links, whatever they name, and nothing behind one is read")
    func links() async throws {
        let folders = try Folders()
        try folders.write("inside/file")
        let far = "/" + String(repeating: "far/", count: 60) + "away"
        let links = ["absolute": "/etc", "up": "../../..", "folder": "inside", "dangling": "nowhere", "long": far]
        for (name, target) in links {
            try FileManager.default.createSymbolicLink(atPath: "\(folders.source)/\(name)", withDestinationPath: target)
        }
        try await folders.send()
        for (name, target) in links {
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: "\(folders.copy)/\(name)") == target)
        }
        #expect(try folders.names(in: folders.copy) == Set(links.keys).union(["inside", "inside/file"]))
    }

    @Test("sockets and pipes stay behind")
    func special() async throws {
        let folders = try Folders()
        try folders.write("file")
        try #require(mkfifo("\(folders.source)/pipe", 0o644) == 0)
        try await folders.send()
        #expect(try folders.names(in: folders.copy) == ["file"])
    }

    @Test("build folders stay behind, and `target` only beside a build file")
    func skipped() async throws {
        let folders = try Folders()
        for name in ["node_modules/x", "app/.venv/x", "rust/Cargo.toml", "rust/target/x", "docs/target/x", ".build"] {
            try folders.write(name)
        }
        try await folders.send(skipsBuildFolders: true)
        let expected: Set = [
            "app", "rust", "rust/Cargo.toml", "docs", "docs/target", "docs/target/x", ".build",
        ]
        #expect(try folders.names(in: folders.copy) == expected)
        #expect(try TreeWalk.bytes(in: folders.source) == UInt64(expected.count * 4096 + 4 * 5 - 5))
    }

    @Test("a file that changes while it is read ends the stream with a reason", arguments: ["shorter", "longer"])
    func changing(how: String) async throws {
        let folders = try Folders()
        try folders.write("big", [UInt8](repeating: 7, count: 3_000_000))
        let archive = try TreeArchive(folders.source)
        #expect(await archive.next() != nil)
        try #require(truncate("\(folders.source)/big", how == "shorter" ? 1_000_000 : 4_000_000) == 0)
        var chunks = 0
        while await archive.next() != nil { chunks += 1 }
        #expect(chunks < 14)
        #expect(await archive.failure == .changed(Array("big".utf8)))
    }

    @Test("a folder that cannot be read whole is refused with its name")
    func unreadable() async throws {
        let folders = try Folders()
        #expect(throws: TreeFailure.unreadable(Array("\(folders.source)/none".utf8), ENOENT)) {
            try TreeArchive("\(folders.source)/none")
        }
        try FileManager.default.createSymbolicLink(atPath: "\(folders.source)/link", withDestinationPath: "/etc")
        #expect(throws: TreeFailure.unreadable(Array("\(folders.source)/link".utf8), ENOTDIR)) {
            try TreeArchive("\(folders.source)/link")
        }
        try folders.write(Array(repeating: "d", count: TreeWalk.maximumDepth).joined(separator: "/") + "/file")
        #expect(throws: TreeFailure.self) { try TreeWalk.bytes(in: folders.source) }
        let archive = try TreeArchive(folders.source)
        while await archive.next() != nil {}
        guard case .tooDeep = await archive.failure else {
            Issue.record("\(String(describing: await archive.failure))")
            return
        }
    }

    @Test("a name shown to the owner cannot move their terminal")
    func shownNames() {
        #expect(TreeFailure.changed(Array("a\u{1b}[2J".utf8)).description == "a?[2J changed while rv read it")
    }
}
