import Foundation
import Glibc
import RVBoxHost
import RVTestLaws
import Testing
@testable import RVFirecracker

/// A message of the guest's kernel, byte by byte as `linux/fuse.h` lays it out.
struct FuseMessage {
    var bytes: [UInt8] = []

    init(_ code: UInt32, node: UInt64 = 1, unique: UInt64 = 7, _ body: (inout FuseMessage) -> Void = { _ in }) {
        word(0)
        word(code)
        long(unique)
        long(node)
        // uid, gid, pid, extensions.
        words(1000, 1000, 42, 0)
        body(&self)
        bytes.replaceSubrange(0..<4, with: withUnsafeBytes(of: UInt32(bytes.count).littleEndian, Array.init))
    }

    mutating func word(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { bytes += $0 } }
    mutating func long(_ value: UInt64) { withUnsafeBytes(of: value.littleEndian) { bytes += $0 } }
    mutating func words(_ values: UInt32...) { for value in values { word(value) } }
    mutating func longs(_ values: UInt64...) { for value in values { long(value) } }
    mutating func name(_ text: String) { bytes += Array(text.utf8) + [0] }

    static let hello = FuseMessage(26) { $0.word(7); $0.word(45); $0.word(0); $0.word(.max) }
    static func lookup(_ name: String, in node: UInt64 = 1) -> FuseMessage { FuseMessage(1, node: node) { $0.name(name) } }
    static func forget(_ node: UInt64, _ count: UInt64) -> FuseMessage { FuseMessage(2, node: node) { $0.long(count) } }
    static func create(_ name: String, _ flags: Int32, in node: UInt64 = 1) -> FuseMessage {
        FuseMessage(35, node: node) { body in
            body.words(UInt32(flags), 0o644, 0o022, 0)
            body.name(name)
        }
    }
    static func open(_ node: UInt64, _ flags: Int32) -> FuseMessage {
        FuseMessage(14, node: node) { $0.word(UInt32(flags)); $0.word(0) }
    }
    static func write(_ file: UInt64, at offset: UInt64, _ data: [UInt8], node: UInt64 = 2) -> FuseMessage {
        FuseMessage(16, node: node) {
            $0.long(file)
            $0.long(offset)
            $0.word(UInt32(data.count))
            $0.words(0, 0, 0, 0, 0)
            $0.bytes += data
        }
    }
    static func read(_ file: UInt64, at offset: UInt64 = 0, _ count: UInt32 = 4096, code: UInt32 = 15) -> FuseMessage {
        FuseMessage(code, node: 2) {
            $0.long(file)
            $0.long(offset)
            $0.word(count)
            $0.words(0, 0, 0, 0, 0)
        }
    }
    static func rename(_ old: String, to new: String, keeping: Bool = false) -> FuseMessage {
        FuseMessage(keeping ? 45 : 12) {
            $0.long(1)
            if keeping { $0.word(1); $0.word(0) }
            $0.name(old)
            $0.name(new)
        }
    }
    static func resize(_ node: UInt64, _ size: UInt64) -> FuseMessage { change(node, valid: 1 << 3, size: size) }
    static func change(_ node: UInt64, valid: UInt32, size: UInt64 = 0, modified: UInt64 = 0) -> FuseMessage {
        FuseMessage(4, node: node) {
            $0.word(valid)
            $0.word(0)
            $0.longs(0, size, 0, 0, modified, 0)
            $0.words(0, 0, 0, 0o644, 0, 1000, 1000, 0)
        }
    }
}

/// An answer, read back.
private struct Answer: Equatable {
    var error: Int32
    var unique: UInt64
    var body: [UInt8]

    init(_ bytes: [UInt8]) throws {
        func number(_ at: Int, _ count: Int) -> UInt64 { Self.number(bytes, at, count) }
        try #require(bytes.count >= 16 && number(0, 4) == UInt64(bytes.count))
        error = -Int32(truncatingIfNeeded: number(4, 4))
        unique = number(8, 8)
        body = Array(bytes[16...])
    }

    /// The highest number there is when the answer is too short to say.
    static func number(_ bytes: [UInt8], _ at: Int, _ count: Int) -> UInt64 {
        guard at + count <= bytes.count else { return .max }
        return bytes[at..<at + count].reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }

    func long(_ at: Int) -> UInt64 { Self.number(body, at, 8) }
    func word(_ at: Int) -> UInt32 { UInt32(truncatingIfNeeded: Self.number(body, at, 4)) }

    /// Of a lookup or a create.
    var node: UInt64 { long(0) }
    var size: UInt64 { long(40 + 8) }
    var mode: UInt32 { word(40 + 60) }
    var owner: [UInt32] { [word(40 + 68), word(40 + 72)] }
    /// Of a create.
    var createdFile: UInt64 { long(128) }

    var names: [String] {
        var names: [String] = []
        var at = 0
        while at + 24 <= body.count {
            let length = Int(word(at + 16))
            names.append(String(decoding: body[(at + 24)..<(at + 24 + length)], as: UTF8.self))
            at += (24 + length + 7) / 8 * 8
        }
        return names
    }
}

/// A folder and one guest that shares it.
private final class Share {
    let path: String
    var server: FolderShareServer

    init(_ limits: FolderShare.Limits = .init(), at path: String? = nil, greets: Bool = true) throws {
        self.path = path ?? NSTemporaryDirectory() + "rv-share-\(UUID().uuidString)"
        try makeOwnerOnlyDirectory(self.path)
        let owner = FuseOwner(user: 1000, group: 1001)
        server = FolderShareServer(folder: try SharedFolder.open(self.path, limits: limits, owner: owner).get())
        if greets { #expect(try ask(.hello).error == 0) }
    }

    func ask(_ message: FuseMessage) throws -> Answer {
        try Answer(#require(try server.answer(FuseRequest(message.bytes))))
    }

    /// Makes a file with `text` in it, as the guest does; its node.
    @discardableResult
    func put(_ name: String, _ text: String) throws -> UInt64 {
        let made = try ask(.create(name, O_WRONLY | O_CREAT | O_TRUNC))
        try #require(made.error == 0)
        #expect(try ask(.write(made.createdFile, at: 0, Array(text.utf8))).word(0) == UInt32(text.utf8.count))
        #expect(try ask(FuseMessage(18, node: made.node) { $0.long(made.createdFile) }).error == 0)
        return made.node
    }

    func text(_ name: String) throws -> String { try String(contentsOfFile: path + "/" + name, encoding: .utf8) }

    func listing(of node: UInt64 = 1) throws -> [String] {
        let folder = try ask(FuseMessage(27, node: node) { $0.word(0); $0.word(0) })
        try #require(folder.error == 0)
        defer { _ = try? ask(FuseMessage(29, node: node) { $0.long(folder.long(0)) }) }
        var names: [String] = []
        while true {
            // Room for a few entries at a time, as a kernel with little asks.
            let page = try ask(.read(folder.long(0), at: UInt64(names.count), 100, code: 28)).names
            if page.isEmpty { return names }
            names += page
        }
    }

    func remove() { try? FileManager.default.removeItem(atPath: path) }
}

@Suite("Folder share")
struct FolderShareTests {
    @Test("the first words settle on a version, and nothing goes before them")
    func handshake() throws {
        let share = try Share(greets: false)
        defer { share.remove() }
        #expect(throws: FuseWire.Malformed.handshake) { try share.ask(.lookup("a")) }
        #expect(throws: FuseWire.Malformed.handshake) {
            try share.ask(FuseMessage(26) { $0.word(7); $0.word(30); $0.word(0); $0.word(0) })
        }
        let answer = try share.ask(.hello)
        #expect(answer.unique == 7 && answer.body.count == 64)
        #expect([answer.word(0), answer.word(4)] == [7, 31])
        #expect(answer.word(20) == UInt32(FuseWire.maximumData))
        #expect(throws: FuseWire.Malformed.handshake) { try share.ask(.hello) }
    }

    /// What Claude Code does with its login file: a new file beside it,
    /// synced, renamed over it, its mode set.
    @Test("a file written beside another replaces it, and both boxes see that at once")
    func replaces() throws {
        let first = try Share()
        defer { first.remove() }
        let second = try Share(at: first.path)
        try first.put(".credentials.json", "one")
        let old = try second.ask(.lookup(".credentials.json"))
        #expect(old.size == 3 && old.mode == 0o100_600 && old.owner == [1000, 1001])

        let made = try second.ask(.create(".credentials.json.tmp", O_WRONLY | O_CREAT | O_EXCL))
        #expect(made.mode == 0o100_600)
        #expect(try second.ask(.write(made.createdFile, at: 0, Array("second".utf8))).error == 0)
        #expect(try second.ask(FuseMessage(20, node: made.node) { $0.long(made.createdFile); $0.long(0) }).error == 0)
        #expect(try second.ask(.rename(".credentials.json.tmp", to: ".credentials.json")).error == 0)
        #expect(try second.ask(.change(made.node, valid: 1)).error == 0)
        #expect(try first.text(".credentials.json") == "second")
        #expect(try first.listing() == [".", "..", ".credentials.json"])

        let now = try first.ask(.lookup(".credentials.json"))
        #expect(now.size == 6)
        let file = try first.ask(.open(now.node, O_RDONLY))
        // Direct: a read always comes here.
        #expect(file.word(8) == 1)
        #expect(try first.ask(.read(file.long(0))).body == Array("second".utf8))
        #expect(try first.ask(.read(file.long(0), at: 2, 3)).body == Array("con".utf8))

        // rv signs out on the host: gone for every box at the next look.
        #expect(unlink(first.path + "/.credentials.json") == 0)
        #expect(try first.ask(.lookup(".credentials.json")).error == ENOENT)
        #expect(try second.ask(.lookup(".credentials.json")).error == ENOENT)
    }

    @Test("locks made of folders work: one box makes it, the other is told it is there")
    func folderLocks() throws {
        let first = try Share()
        defer { first.remove() }
        let second = try Share(at: first.path)
        let lock = FuseMessage(9) { $0.word(0o777); $0.word(0o022); $0.name("login.lock") }
        let made = try first.ask(lock)
        #expect(made.error == 0)
        #expect(made.mode == 0o040_700)
        #expect(try second.ask(lock).error == EEXIST)
        // The holder keeps it fresh; the other reads the time.
        #expect(try first.ask(.change(made.node, valid: 1 << 5, modified: 1_000_000)).error == 0)
        #expect(try second.ask(.lookup("login.lock")).long(40 + 32) == 1_000_000)
        // It stays empty.
        #expect(try first.ask(.create("x", O_WRONLY | O_CREAT, in: made.node)).error == EPERM)
        #expect(try first.ask(.lookup("x", in: made.node)).error == ENOENT)
        #expect(try first.listing(of: made.node) == [".", ".."])
        #expect(try first.ask(.open(made.node, O_RDONLY)).error == EISDIR)
        #expect(try second.ask(FuseMessage(11) { $0.name("login.lock") }).error == 0)
        #expect(try first.ask(lock).error == 0)
    }

    @Test("a rename that must not replace anything does not")
    func renameKeeps() throws {
        let share = try Share()
        defer { share.remove() }
        try share.put("a", "a")
        try share.put("b", "b")
        #expect(try share.ask(.rename("a", to: "b", keeping: true)).error == EEXIST)
        #expect(try share.ask(.rename("a", to: "c", keeping: true)).error == 0)
        #expect(try share.text("c") == "a" && share.text("b") == "b")
    }

    @Test("a file is cut, grown, appended to and opened in place of a new one")
    func contents() throws {
        let share = try Share()
        defer { share.remove() }
        let node = try share.put("notes", "abcdef")
        #expect(try share.ask(.resize(node, 3)).long(24) == 3)
        let log = try share.ask(.open(node, O_WRONLY | O_APPEND)).long(0)
        // The offset the guest thinks is the end is an old one.
        #expect(try share.ask(.write(log, at: 0, Array("XY".utf8))).error == 0)
        #expect(try share.text("notes") == "abcXY")
        // `>`: the guest did not know that the file was there.
        let again = try share.ask(.create("notes", O_WRONLY | O_CREAT | O_TRUNC))
        #expect(again.error == 0 && again.node == node && again.size == 0)
        #expect(try share.ask(.create("notes", O_WRONLY | O_CREAT | O_EXCL)).error == EEXIST)
        // A read-only file is not written through.
        let reading = try share.ask(.open(node, O_RDONLY)).long(0)
        #expect(try share.ask(.write(reading, at: 0, [1])).error == EBADF)
    }

    // MARK: A hostile guest

    @Test("no name leads out of the folder", arguments: ["..", ".", "a/b", "../x", "/etc/passwd", ""])
    func names(name: String) throws {
        let share = try Share()
        defer { share.remove() }
        #expect(try share.ask(.lookup(name)).error == EINVAL)
        #expect(try share.ask(.create(name, O_WRONLY | O_CREAT)).error == EINVAL)
        #expect(try share.ask(.rename(name, to: "x")).error == EINVAL)
        #expect(try share.ask(FuseMessage(10) { $0.name(name) }).error == EINVAL)
        #expect(try share.listing() == [".", ".."])
    }

    @Test("links, pipes and other odd files of the host are not there, and none can be made")
    func onlyFiles() throws {
        let share = try Share()
        defer { share.remove() }
        let outside = share.path + "-outside"
        try "secret".write(toFile: outside, atomically: false, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: outside) }
        #expect(symlink(outside, share.path + "/link") == 0)
        #expect(mkfifo(share.path + "/pipe", 0o600) == 0)
        for name in ["link", "pipe"] {
            #expect(try share.ask(.lookup(name)).error == ENOENT)
        }
        #expect(try share.listing() == [".", ".."])
        // Without a look first. The pipe has no reader, and holds nobody up.
        #expect(try share.ask(.create("link", O_WRONLY | O_CREAT | O_TRUNC)).error == ELOOP)
        #expect(try share.ask(.create("pipe", O_RDONLY | O_CREAT)).error == ENOENT)
        #expect(try String(contentsOfFile: outside, encoding: .utf8) == "secret")
        // SYMLINK, MKNOD, LINK, and an exchange of two names.
        for code: UInt32 in [6, 8, 13] { #expect(try share.ask(FuseMessage(code) { $0.name("x") }).error == EPERM) }
        #expect(try share.ask(FuseMessage(45) { $0.long(1); $0.word(2); $0.word(0); $0.name("a"); $0.name("b") }).error == EPERM)
        // READLINK, GETXATTR, IOCTL, and one that does not exist.
        for code: UInt32 in [5, 22, 39, 4000] { #expect(try share.ask(FuseMessage(code)).error == ENOSYS) }
    }

    @Test("numbers rv never gave mean nothing")
    func madeUpNumbers() throws {
        let share = try Share()
        defer { share.remove() }
        #expect(try share.ask(FuseMessage(3, node: 99) { $0.long(0); $0.long(0) }).error == ESTALE)
        #expect(try share.ask(.open(99, O_RDWR)).error == ESTALE)
        #expect(try share.ask(.read(99)).error == EBADF)
        #expect(try share.ask(.write(99, at: 0, [1])).error == EBADF)
        #expect(try share.ask(.read(99, code: 28)).error == EBADF)
        #expect(try share.server.answer(FuseRequest(FuseMessage.forget(99, 5).bytes)) == nil)
        #expect(try share.ask(.open(1, O_RDONLY)).error == EISDIR)
        #expect(try share.ask(.resize(1, 0)).error == EISDIR)
    }

    @Test("the folder can neither fill the disk nor use up the holder's descriptors")
    func limits() throws {
        let share = try Share(.init(entries: 3, fileBytes: 10, nodes: 2, open: 2))
        defer { share.remove() }
        let node = try share.put("a", "0123456789")
        let file = try share.ask(.open(node, O_RDWR)).long(0)
        #expect(try share.ask(.write(file, at: 5, Array("abcdef".utf8))).error == EFBIG)
        #expect(try share.ask(.write(file, at: .max, [1])).error == EFBIG)
        #expect(try share.ask(.resize(node, 11)).error == EFBIG)
        #expect(try share.ask(.read(file, at: .max)).error == EINVAL)
        #expect(try share.text("a") == "0123456789")
        // The second file is the second open one and the second node.
        #expect(try share.ask(.create("b", O_WRONLY | O_CREAT)).error == 0)
        #expect(try share.ask(.open(node, O_RDONLY)).error == ENFILE)
        #expect(try share.ask(FuseMessage(27)).error == ENFILE)
        #expect(try share.ask(FuseMessage(18, node: node) { $0.long(file) }).error == 0)
        #expect(FileManager.default.createFile(atPath: share.path + "/c", contents: nil))
        #expect(try share.ask(.lookup("c")).error == ENFILE)
        #expect(try share.ask(.create("d", O_WRONLY | O_CREAT)).error == ENOSPC)
        #expect(try share.ask(FuseMessage(9) { $0.word(0); $0.word(0); $0.name("d") }).error == ENOSPC)
        // A node the kernel drops makes room for another.
        #expect(try share.server.answer(FuseRequest(FuseMessage.forget(node, 1).bytes)) == nil)
        #expect(try share.ask(.lookup("c")).error == 0)
    }

    @Test("a node lasts until the kernel dropped every lookup of it")
    func forgets() throws {
        let share = try Share()
        defer { share.remove() }
        let node = try share.put("a", "x")
        #expect(try share.ask(.lookup("a")).node == node)
        func exists() throws -> Bool { try share.ask(FuseMessage(3, node: node) { $0.long(0); $0.long(0) }).error == 0 }
        #expect(try share.server.answer(FuseRequest(FuseMessage.forget(node, 1).bytes)) == nil)
        #expect(try exists())
        let batch = FuseMessage(42) { $0.word(2); $0.word(0); $0.longs(node, 1, 55, 1) }
        #expect(try share.server.answer(FuseRequest(batch.bytes)) == nil)
        #expect(try exists() == false)
        #expect(try share.ask(.lookup("a")).node > node)
    }

    @Test("a folder that is a link, someone else's to enter, or missing is not shared")
    func unsafeFolders() throws {
        let share = try Share()
        defer { share.remove() }
        let owner = FuseOwner(user: 1000, group: 1000)
        func failure(_ path: String) -> Int32? {
            guard case .failure(let failure) = SharedFolder.open(path, limits: .init(), owner: owner) else { return nil }
            return failure.code
        }
        #expect(failure(share.path) == nil)
        #expect(failure(share.path + "/none") == ENOENT)
        let link = share.path + "-link"
        #expect(symlink(share.path, link) == 0)
        defer { unlink(link) }
        #expect(failure(link) == ENOTDIR)
        #expect(chmod(share.path, 0o750) == 0)
        #expect(failure(share.path) == EACCES)
    }

    // MARK: The connection

    @Test("the owner comes first, then messages in pieces of any size, until the guest leaves")
    func connection() async throws {
        let share = try Share()
        defer { share.remove() }
        var ends: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &ends) == 0)
        let (guest, host) = (ends[0], ends[1])
        let folder = FolderShare(path: share.path)
        let served = Task.detached { folder.serve(host) }
        let stream = [0xE8, 3, 0, 0, 0xE9, 3, 0, 0] + FuseMessage.hello.bytes + FuseMessage.lookup("none").bytes
        for byte in stream { #expect(writeAll(guest, [byte])) }
        var answers = [UInt8](repeating: 0, count: 80 + 16)
        var got = 0
        while got < answers.count {
            var chunk = [UInt8](repeating: 0, count: answers.count - got)
            let count = readSome(guest, &chunk)
            try #require(count > 0)
            answers.replaceSubrange(got..<(got + count), with: chunk.prefix(count))
            got += count
        }
        #expect(try Answer(Array(answers.prefix(80))).word(0) == 7)
        #expect(try Answer(Array(answers.suffix(16))).error == ENOENT)
        HostSocket.close(guest)
        #expect(await served.value)
    }

    @Test("what is not FUSE ends the share", arguments: [
        [UInt8](repeating: 0xFF, count: 48), [8, 0, 0, 0, 0, 0, 0, 0] + [39, 0, 0, 0],
        [8, 0, 0, 0, 0, 0, 0, 0] + FuseMessage.lookup("a").bytes,
    ])
    func garbage(stream: [UInt8]) async throws {
        let share = try Share()
        defer { share.remove() }
        var ends: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &ends) == 0)
        let (guest, host) = (ends[0], ends[1])
        let folder = FolderShare(path: share.path)
        let served = Task.detached { folder.serve(host) }
        #expect(writeAll(guest, stream))
        #expect(await served.value == false)
        var rest: [UInt8] = [0]
        // Ended, or reset with bytes nobody read.
        #expect(readSome(guest, &rest) <= 0)
        HostSocket.close(guest)
    }
}
