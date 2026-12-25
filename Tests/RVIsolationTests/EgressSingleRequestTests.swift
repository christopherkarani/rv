#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation
import RVDomain
import Synchronization
import Testing
@testable import RVEgress
@testable import RVIsolation
#if os(Linux)
// MemberImportVisibility files timeval members under the toolchain's shim module on Linux.
import SwiftOverlayShims
#endif

/// A plain-HTTP connection through the proxy carries one request: whatever
/// follows it never reaches the server the first one was admitted for.
@Suite struct EgressSingleRequestTests {
    @Test func headerIsRewrittenToEndTheConnection() throws {
        let request = try #require(EgressSingleRequest(
            header: "POST http://h/ HTTP/1.1\r\nHost: h\r\nProxy-Connection: keep-alive\r\nConnection: keep-alive,\r\n Upgrade\r\nUpgrade: h2c\r\nX: 1\r\nContent-Length: 5\r\n\r\n"))
        #expect(request.header == "POST http://h/ HTTP/1.1\r\nHost: h\r\nX: 1\r\nContent-Length: 5\r\nConnection: close\r\n\r\n")
        #expect(request.body == EgressSingleRequest.Body(length: 5))
        #expect(EgressSingleRequest(header: "GET http://h/ HTTP/1.1\r\n\r\n")?.body.isComplete == true)
    }

    @Test(arguments: [
        "Content-Length: 5\r\nContent-Length: 6", "Content-Length: 5\r\nTransfer-Encoding: chunked",
        "Transfer-Encoding: gzip, chunked", "Transfer-Encoding: identity", "Content-Length: +5", "Content-Length: -1",
        "Content-Length: 5, 5", "Content-Length: ", "Content-Length : 5", "Content-Length: 5\r\n 0",
        "Content-Length: 99999999999999999999", "X: a\nContent-Length: 5", "X: a\rContent-Length: 5",
    ])
    func uncertainFramingIsRefused(_ fields: String) {
        #expect(EgressSingleRequest(header: "POST http://h/ HTTP/1.1\r\nHost: h\r\n\(fields)\r\n\r\n") == nil)
    }

    /// Bytes past the body, by how the stream was cut up.
    @Test(arguments: [1, 3, 4_096])
    func bodyEndsWhereItsFramingSays(_ step: Int) {
        let next = "GET http://other/ HTTP/1.1\r\n\r\n"
        for (body, start) in [
            ("hello", EgressSingleRequest.Body(length: 5)),
            ("5\r\nhello\r\nA;x=y\r\n0123456789\r\n0\r\n\r\n", .chunked),
            ("0\r\nTrailer: v\r\n\r\n", .chunked),
        ] {
            var relay = EgressSingleRequestRelay(body: start)
            var sent: [UInt8] = []
            let bytes = Array((body + next).utf8)
            for at in stride(from: 0, to: bytes.count, by: step) {
                var chunk = Array(bytes[at..<min(at + step, bytes.count)])
                let whole = relay.trim(&chunk)
                #expect(whole)
                sent += chunk
            }
            #expect(String(decoding: sent, as: UTF8.self) == body)
            #expect(relay.body.isComplete)
            #expect(relay.droppedMore)
        }
    }

    @Test(arguments: ["zz\r\n", "\r\n", "5\nhello", "5\r\nhelloXX", "10000000000000000\r\n"])
    func brokenChunksEndTheRelay(_ sent: String) {
        var body = EgressSingleRequest.Body.chunked
        let taken = body.take(Array(sent.utf8))
        #expect(taken == nil)
    }

    /// Two requests down one connection, as a client reusing it sends them:
    /// the first server sees one, without the proxy credential, and the
    /// connection ends even though that server keeps it open.
    @Test(arguments: [false, true]) func secondRequestNeverReachesTheFirstServer(_ pipelined: Bool) throws {
        let server = try #require(OneShotServer(answer: "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", closes: false))
        let credential = EgressProxyCredential()
        let proxy = EgressProxy(
            grants: [credential: EgressGrant(principal: EgressPrincipal(rawValue: "a"), policy: .publicHTTPS)],
            record: { _ in })
        let client = try #require(OneShotServer.connect(port: try proxy.start().get()))
        defer {
            close(client)
            proxy.stop()
        }
        let auth = "Proxy-Authorization: Bearer \(credential.rawValue)\r\n"
        let first = "POST http://127.0.0.1:\(server.port)/a HTTP/1.1\r\n\(auth)Content-Length: 4\r\n\r\nbody"
        let second = "GET http://169.254.169.254/b HTTP/1.1\r\n\(auth)\r\n"
        #expect(OneShotServer.send(client, first + (pipelined ? second : "")))
        #expect(OneShotServer.read(client, until: "ok").hasSuffix("ok"))
        if pipelined == false { #expect(OneShotServer.send(client, second)) }
        #expect(OneShotServer.read(client, until: nil).isEmpty)
        let seen = server.finish(client: client)
        #expect(seen.hasPrefix("POST http://127.0.0.1:"))
        #expect(seen.hasSuffix("Connection: close\r\n\r\nbody"))
        #expect(seen.contains("169.254") == false)
        #expect(seen.contains(credential.rawValue) == false)
    }

    /// A client that ends its side after asking still gets the whole answer.
    /// It reads slowly, so the server's hangup reaches the proxy while much
    /// of the answer is still unread there.
    @Test func halfClosedClientGetsTheWholeAnswer() throws {
        let size = 2_000_000
        let server = try #require(OneShotServer(answer: String(repeating: "x", count: size), closes: true))
        let proxy = EgressProxy(record: { _ in })
        let client = try #require(OneShotServer.connect(port: try proxy.start().get(), receiveBuffer: 32_768))
        defer {
            close(client)
            proxy.stop()
        }
        #expect(OneShotServer.send(client, "GET http://127.0.0.1:\(server.port)/ HTTP/1.1\r\n\r\n"))
        shutdown(client, Int32(SHUT_WR))
        usleep(300_000)
        #expect(OneShotServer.read(client, until: nil, pause: 2000).utf8.count == size)
        _ = server.finish(client: client)
    }
}

/// Accepts one connection, answers once the request is in, then keeps
/// reading until the peer ends.
private final class OneShotServer: Sendable {
    let port: Int
    private let listener: Int32
    private let seen = Mutex("")
    private let done = DispatchSemaphore(value: 0)

    init?(answer: String, closes: Bool) {
        let fd = Self.socketFD()
        var address = Self.loopback(0)
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        var length = size
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, size) == 0 && listen(fd, 4) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound else {
            close(fd)
            return nil
        }
        listener = fd
        port = Int(UInt16(bigEndian: address.sin_port))
        Thread.detachNewThread { [self] in
            defer { done.signal() }
            let peer = accept(fd, nil, nil)
            guard peer >= 0 else { return }
            defer { close(peer) }
            Self.limit(peer)
            var answered = false
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = recv(peer, &buffer, buffer.count, 0)
                guard count > 0 else { return }
                let whole = seen.withLock { text -> Bool in
                    text += String(decoding: buffer[..<count], as: UTF8.self)
                    return text.contains("\r\n\r\n") && (text.hasPrefix("GET") || text.contains("body"))
                }
                if whole, answered == false {
                    answered = true
                    _ = Self.send(peer, answer)
                    if closes { return }
                }
            }
        }
    }

    /// Everything the server was sent, once its connection ended. The
    /// client's own end comes first, as a client that read to the end does.
    func finish(client: Int32) -> String {
        shutdown(client, Int32(SHUT_RDWR))
        #expect(done.wait(timeout: .now() + 30) == .success)
        close(listener)
        return seen.withLock { $0 }
    }

    static func connect(port: Int, receiveBuffer: Int32? = nil) -> Int32? {
        let fd = socketFD()
        if var receiveBuffer {
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &receiveBuffer, socklen_t(MemoryLayout<Int32>.size))
        }
        var address = loopback(port)
        let ok = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #if canImport(Darwin)
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                #else
                Glibc.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                #endif
            }
        }
        guard ok else {
            close(fd)
            return nil
        }
        limit(fd)
        return fd
    }

    static func send(_ fd: Int32, _ text: String) -> Bool {
        let bytes = Array(text.utf8)
        var sent = 0
        while sent < bytes.count {
            let count = bytes[sent...].withUnsafeBytes { raw -> Int in
                #if canImport(Darwin)
                Darwin.send(fd, raw.baseAddress, raw.count, Int32(MSG_NOSIGNAL))
                #else
                Glibc.send(fd, raw.baseAddress, raw.count, Int32(MSG_NOSIGNAL))
                #endif
            }
            guard count > 0 else { return false }
            sent += count
        }
        return true
    }

    /// Reads until `end` shows up, or to the end of the stream.
    static func read(_ fd: Int32, until end: String?, pause: UInt32 = 0) -> String {
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            if let end, String(decoding: bytes, as: UTF8.self).contains(end) { break }
            let count = recv(fd, &buffer, buffer.count, 0)
            guard count > 0 else {
                #expect(count == 0, "the connection was not ended cleanly")
                break
            }
            bytes += buffer[..<count]
            if pause > 0 { usleep(pause) }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// No read in these tests may wait forever.
    private static func limit(_ fd: Int32) {
        var limit = timeval(tv_sec: 20, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    }

    private static func socketFD() -> Int32 {
        #if canImport(Darwin)
        socket(AF_INET, SOCK_STREAM, 0)
        #else
        socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
    }

    private static func loopback(_ port: Int) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }
}
