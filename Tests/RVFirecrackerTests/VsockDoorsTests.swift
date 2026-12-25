import Foundation
import Glibc
import Synchronization
import Testing
@testable import RVBoxHost
@testable import RVFirecracker

@Suite("Relay frames")
struct RelayFramesTests {
    private struct Outcome: Equatable {
        var bytes: [UInt8]
        var isOver: Bool
    }

    private func read(_ stream: [UInt8], inPiecesOf size: Int) throws -> Outcome {
        var reader = RelayFrames.Reader()
        var out: [UInt8] = []
        for start in stride(from: 0, to: stream.count, by: size) {
            var piece = stream[start..<min(start + size, stream.count)]
            while let bytes = try reader.next(&piece) { out += bytes }
        }
        return Outcome(bytes: out, isOver: reader.isOver)
    }

    @Test("bytes come out in order however they arrive, and the end is the empty frame", arguments: [1, 3, 4, 5, 70_000])
    func pieces(size: Int) throws {
        let first = (0..<RelayFrames.maximum).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        let stream = RelayFrames.frame(first[...]) + RelayFrames.frame([7]) + RelayFrames.frame([8, 9])
        #expect(try read(stream, inPiecesOf: size) == Outcome(bytes: first + [7, 8, 9], isOver: false))
        #expect(try read(stream + RelayFrames.end, inPiecesOf: size) == Outcome(bytes: first + [7, 8, 9], isOver: true))
        // Nothing after the end is anyone's.
        #expect(try read(stream + RelayFrames.end + [0, 0, 0, 1, 5], inPiecesOf: size) == Outcome(bytes: first + [7, 8, 9], isOver: true))
    }

    @Test("a frame longer than the guest relay's is an error", arguments: [[0, 0, 128, 1], [255, 255, 255, 255]])
    func tooLong(header: [UInt8]) {
        #expect(throws: RelayFrames.Invalid.self) { try read(header + [1], inPiecesOf: 5) }
    }

    @Test("both programs agree on the largest frame")
    func sameAsTheGuest() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: repository.appendingPathComponent("Sources/rv-guest-relay/rv_guest_relay.c"), encoding: .utf8)
        #expect(source.contains("#define RV_FRAME_MAX \(RelayFrames.maximum)\n"))
        #expect(source.contains("#define RV_FRAME_HEADER \(RelayFrames.headerBytes)\n"))
    }
}

/// The host's half of a relayed connection; the test plays the guest and
/// the relay behind the unix socket.
@Suite("Vsock doors", .timeLimit(.minutes(1)))
struct VsockDoorsTests {
    /// A unix socket that hands each connection to `body` on a thread.
    private static func serve(_ path: String, _ body: @escaping @Sendable (Int32) -> Void) throws -> Int32 {
        let listener = try HostRelay.bindListener(path: path).get()
        Thread.detachNewThread {
            while case let client = accept(listener, nil, nil), client >= 0 {
                Thread.detachNewThread {
                    body(client)
                    HostSocket.close(client)
                }
            }
        }
        return listener
    }

    private static func all(_ fd: Int32) -> [UInt8] {
        var out: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while case let count = readSome(fd, &buffer), count > 0 { out += buffer[..<count] }
        return out
    }

    private static func echo(_ fd: Int32) {
        _ = writeAll(fd, all(fd))
        HostSocket.endSending(fd)
    }

    /// What the guest says, and the box's doors: port 41000 into the host
    /// to `relay`, and `out.sock` out of it to the guest's port 7.
    private func withDoors(
        guest: @escaping @Sendable (FakeGuest.Peer) -> Void = { _ in }, relay: @escaping @Sendable (Int32) -> Void = { _ in },
        _ body: (_ into: () throws -> FakeGuest.Peer, _ outOf: () throws -> Int32, VsockDoors) throws -> Void
    ) throws {
        let fake = try FakeGuest(relays: [7: guest]) { _ in }
        let folder = fake.folder
        let listener = try Self.serve("\(folder)/p.sock", relay)
        defer { HostSocket.shutDown(listener) }
        let doors = try VsockDoors.open(
            fake.channel, into: [.init(port: 41_000, socket: "\(folder)/p.sock")],
            outOf: [.init(port: 7, socket: "\(folder)/out.sock")])
        defer { doors.stop() }
        try body(
            { FakeGuest.Peer(try #require(connectUnix(path: "\(folder)/v.sock_41000"))) },
            { try #require(connectUnix(path: "\(folder)/out.sock")) }, doors)
    }

    private static let big = (0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 131 &+ $0 >> 9) }

    @Test("the guest's bytes reach the relay, the answer comes back whole, and the host closes last of all")
    func intoTheHost() throws {
        try withDoors(relay: Self.echo) { into, _, _ in
            let guest = try into()
            Thread.detachNewThread {
                for start in stride(from: 0, to: Self.big.count, by: 30_000) {
                    guest.raw(RelayFrames.frame(Self.big[start..<min(start + 30_000, Self.big.count)]))
                }
                guest.raw(RelayFrames.end)
            }
            var answer: [UInt8] = []
            while let bytes = guest.relayed(), bytes.isEmpty == false { answer += bytes }
            #expect(answer == Self.big)
            // The end, then the close.
            #expect(guest.bytes(1) == nil)
            HostSocket.close(guest.fd)
        }
    }

    @Test("a connection of the host's reaches the guest's port, ends and all")
    func outOfTheHost() throws {
        try withDoors(guest: { peer in
            var asked: [UInt8] = []
            while let bytes = peer.relayed(), bytes.isEmpty == false { asked += bytes }
            peer.relay("got \(asked.count) ")
            peer.relay("bytes")
            peer.raw(RelayFrames.end)
            // The guest never closes first.
            #expect(peer.bytes(1) == nil)
        }) { _, outOf, _ in
            let host = try outOf()
            #expect(writeAll(host, Self.big))
            HostSocket.endSending(host)
            #expect(String(decoding: Self.all(host), as: UTF8.self) == "got 3000000 bytes")
            HostSocket.close(host)
        }
    }

    @Test("each side may stop first and still hear the other")
    func oneSideStops() throws {
        try withDoors(relay: { fd in
            _ = writeAll(fd, Array("hello".utf8))
            HostSocket.endSending(fd)
            #expect(String(decoding: Self.all(fd), as: UTF8.self) == "later")
        }) { into, _, _ in
            let guest = try into()
            #expect(guest.relayed() == Array("hello".utf8))
            #expect(guest.relayed() == [])
            usleep(50_000)
            guest.relay("later")
            guest.raw(RelayFrames.end)
            #expect(guest.bytes(1) == nil)
            HostSocket.close(guest.fd)
        }
    }

    @Test("a guest that is gone without its end, or sends what no relay does, loses the connection both ways")
    func cutOff() throws {
        let ended = Mutex(0)
        try withDoors(relay: { fd in
            _ = Self.all(fd)
            // Not a half-close: nothing more can be sent either.
            var tries = 0
            while tries < 100, writeAll(fd, [1]) { usleep(10_000); tries += 1 }
            if tries < 100 { ended.withLock { $0 += 1 } }
        }) { into, _, _ in
            let gone = try into()
            gone.relay("part")
            HostSocket.close(gone.fd)
            let bad = try into()
            bad.raw([0, 1, 0, 0])
            #expect(bad.bytes(1) == nil)
            HostSocket.close(bad.fd)
            for _ in 0..<200 where ended.withLock({ $0 }) < 2 { usleep(10_000) }
            #expect(ended.withLock { $0 } == 2)
        }
    }

    @Test("a relay that answers and hangs up is heard, and the guest stops sending to it")
    func deafRelay() throws {
        try withDoors(relay: { fd in _ = writeAll(fd, Array("no".utf8)) }) { into, _, _ in
            let guest = try into()
            #expect(guest.relayed() == Array("no".utf8))
            #expect(guest.relayed() == [])
            var sent = 0
            while sent < 1000, writeAll(guest.fd, RelayFrames.frame(Self.big[..<30_000])) { sent += 1 }
            #expect(sent < 1000)
            HostSocket.close(guest.fd)
        }
    }

    @Test("a port rv answers itself takes the guest's bytes as they are, from one connection at a time")
    func service() throws {
        let fake = try FakeGuest { _ in }
        let doors = try VsockDoors.open(fake.channel, into: [], outOf: [], services: [
            .init(port: 6) { connection in
                Self.echo(connection)
                HostSocket.close(connection)
            }
        ])
        defer { doors.stop() }
        func connect() throws -> Int32 { try #require(connectUnix(path: "\(fake.folder)/v.sock_6")) }
        let first = try connect()
        #expect(writeAll(first, Array("raw".utf8)))
        usleep(50_000)
        let second = try connect()
        #expect(Self.all(second).isEmpty)
        HostSocket.close(second)
        HostSocket.endSending(first)
        #expect(Self.all(first) == Array("raw".utf8))
        HostSocket.close(first)
        // The next one has its turn once the first is over.
        var answer: [UInt8] = []
        for _ in 0..<100 where answer.isEmpty {
            usleep(10_000)
            let third = try connect()
            _ = writeAll(third, [7])
            HostSocket.endSending(third)
            answer = Self.all(third)
            HostSocket.close(third)
        }
        #expect(answer == [7])
    }

    @Test("nothing behind a door: the connection closes")
    func nobodyThere() throws {
        let fake = try FakeGuest { _ in }
        let doors = try VsockDoors.open(
            fake.channel, into: [.init(port: 5, socket: "\(fake.folder)/none.sock")],
            outOf: [.init(port: 9, socket: "\(fake.folder)/out.sock")])
        defer { doors.stop() }
        for path in ["v.sock_5", "out.sock"] {
            let fd = try #require(connectUnix(path: "\(fake.folder)/\(path)"))
            #expect(Self.all(fd).isEmpty)
            HostSocket.close(fd)
        }
    }

    @Test("connections past the limit are turned away, and room comes back")
    func limit() throws {
        try withDoors(relay: { _ = Self.all($0) }) { into, _, _ in
            let held = try (0..<128).map { _ in try into() }
            let over = try into()
            #expect(over.bytes(1) == nil)
            HostSocket.close(over.fd)
            held.forEach { HostSocket.close($0.fd) }
            // Each closes on a thread of its own.
            var answered = false
            for _ in 0..<200 where answered == false {
                let again = try into()
                again.raw(RelayFrames.end)
                answered = again.relayed() == []
                HostSocket.close(again.fd)
                if answered == false { usleep(10_000) }
            }
            #expect(answered)
        }
    }

    @Test("only this user can open a door, and stopping takes them away")
    func sockets() throws {
        try withDoors { _, _, doors in
            let folder = try #require(doors.paths.first.map { ($0 as NSString).deletingLastPathComponent })
            #expect(doors.paths == ["\(folder)/v.sock_41000", "\(folder)/out.sock"])
            for path in doors.paths {
                var info = stat()
                #expect(lstat(path, &info) == 0 && info.st_mode & 0o7777 == 0o600)
            }
            // A name that is taken: none of the doors stays.
            #expect(throws: SetupError.self) {
                try VsockDoors.open(
                    GuestChannel(socketPath: "\(folder)/w.sock"), into: [.init(port: 1, socket: "\(folder)/x")],
                    outOf: [.init(port: 2, socket: "\(folder)/missing/out.sock")])
            }
            #expect(FileManager.default.fileExists(atPath: "\(folder)/w.sock_1") == false)
            doors.stop()
            #expect(doors.paths.allSatisfy { FileManager.default.fileExists(atPath: $0) == false })
        }
    }
}
