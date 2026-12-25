import Foundation
import Glibc
import Synchronization
import Testing
@testable import RVBoxHost
@testable import RVFirecracker

/// The VM's side of the wire, played by a test: it accepts one connection
/// after another as Firecracker does and hands each to `body` on a thread.
final class FakeGuest: Sendable {
    let folder: String
    let channel: GuestChannel
    private let stop = ListenerBox()

    /// `body` plays rv's program in the guest, `relays` what else listens
    /// there, by vsock port. Any other port is refused.
    init(
        answer: String = "OK 1073741824\n", patience: Int = 5, relays: [UInt32: @Sendable (Peer) -> Void] = [:],
        _ body: @escaping @Sendable (Peer) -> Void
    ) throws {
        signal(SIGPIPE, SIG_IGN)
        var template = Array("/tmp/rvfg.XXXXXX".utf8CString)
        let made = template.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress!) != nil }
        try #require(made)
        folder = String(decoding: template.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let path = "\(folder)/v.sock"
        channel = GuestChannel(socketPath: path, patience: patience)
        let listener = try HostRelay.bindListener(path: path).get()
        stop.value.withLock { $0 = listener }
        let bodies = relays.merging([GuestWire.port: body]) { $1 }
        Thread.detachNewThread {
            while true {
                let client = accept(listener, nil, nil)
                guard client >= 0 else { return }
                Thread.detachNewThread {
                    let peer = Peer(client)
                    let words = peer.line().split(separator: " ")
                    if words.count == 2, words[0] == "CONNECT", let body = UInt32(words[1]).flatMap({ bodies[$0] }),
                        writeAll(client, Array(answer.utf8))
                    { body(peer) }
                    HostSocket.close(client)
                }
            }
        }
    }

    deinit {
        stop.value.withLock { HostSocket.shutDown($0) }
        try? FileManager.default.removeItem(atPath: folder)
    }

    final class ListenerBox: Sendable { let value = Mutex<Int32>(-1) }

    /// One accepted connection.
    struct Peer: Sendable {
        let fd: Int32

        init(_ fd: Int32) { self.fd = fd }

        func bytes(_ count: Int) -> [UInt8]? {
            var out = [UInt8]()
            while out.count < count {
                var chunk = [UInt8](repeating: 0, count: count - out.count)
                let got = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
                guard got > 0 else { return nil }
                out += chunk[0..<got]
            }
            return out
        }

        func line() -> String {
            var out = [UInt8]()
            while let byte = bytes(1), byte[0] != 0x0a { out += byte }
            return String(decoding: out, as: UTF8.self)
        }

        /// The host's next frame; nil when it closed.
        func frame() -> (type: Character, payload: [UInt8])? {
            guard let header = bytes(5) else { return nil }
            let length = header[1...].reduce(0) { $0 << 8 | Int($1) }
            guard let payload = length == 0 ? [] : bytes(length) else { return nil }
            return (Character(UnicodeScalar(header[0])), payload)
        }

        /// The request's frames as text, up to `G`.
        func request() -> [String] {
            var out: [String] = []
            while let frame = frame() {
                if frame.type == "G" { return out }
                out.append(frame.type == "T" ? "T \(frame.payload)" : "\(frame.type) \(String(decoding: frame.payload, as: UTF8.self))")
            }
            return out
        }

        func send(_ type: Character, _ payload: [UInt8] = []) { _ = writeAll(fd, GuestWire.frame(type, payload)) }
        func send(_ type: Character, _ text: String) { send(type, Array(text.utf8)) }
        func raw(_ bytes: [UInt8]) { _ = writeAll(fd, bytes) }
        /// The next relayed bytes; empty at the host's end, nil when it closed.
        func relayed() -> [UInt8]? {
            guard let header = bytes(RelayFrames.headerBytes) else { return nil }
            let length = header.reduce(0) { $0 << 8 | Int($1) }
            return length == 0 ? [] : bytes(length)
        }
        func relay(_ text: String) { raw(RelayFrames.frame(Array(text.utf8)[...])) }
        /// Until the host closes.
        func waitForClose() { while frame() != nil {} }
    }
}
