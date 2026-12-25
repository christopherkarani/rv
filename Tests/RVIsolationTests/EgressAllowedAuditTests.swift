#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVHistory
import Synchronization
import Testing
@testable import RVEgress
@testable import RVIsolation

/// `egress.allowed`: one row the first time a runtime's proxy dials an
/// external host, never again for that host, bounded, and never in the
/// connection's way.
@Suite("Egress first allowed call per site")
struct EgressAllowedAuditTests {
    @Test func firstCallPerHostWritesOneRowWithThePortOnly() {
        let rows = Rows()
        let audit = EgressAllowedAudit(workspace: "W1", runtime: "R1", write: rows.append)
        #expect(audit.note(host: "api.example.com", port: 443))
        #expect(audit.note(host: "API.example.com", port: 8443) == false)
        #expect(audit.note(host: "cdn.example.com", port: 80))
        rows.await(2)
        let written = rows.all
        #expect(written.map(\.subject) == ["api.example.com", "cdn.example.com"])
        let first = written.first
        #expect(first?.kind == .egressAllowed)
        #expect(first?.decision == .allowed)
        #expect(first?.workspace == "W1")
        #expect(first?.runtime == "R1")
        #expect(first?.source == "egress-proxy")
        #expect(first?.detail == ["port": "443"])
        #expect(first?.reason == nil)
    }

    @Test func pastTheLimitNothingMoreIsRecorded() {
        let rows = Rows()
        let audit = EgressAllowedAudit(workspace: nil, runtime: nil, limit: 2, write: rows.append)
        #expect(audit.note(host: "a.example", port: 443))
        #expect(audit.note(host: "b.example", port: 443))
        #expect(audit.note(host: "c.example", port: 443) == false)
        #expect(audit.note(host: "a.example", port: 443) == false)
        rows.await(2)
        usleep(50_000)
        #expect(rows.all.map(\.subject) == ["a.example", "b.example"])
    }

    /// A write that never returns holds no connection: `note` only queues.
    @Test func aStuckWriteDoesNotHoldTheCaller() {
        let gate = DispatchSemaphore(value: 0)
        let audit = EgressAllowedAudit(workspace: nil, runtime: nil, write: { _ in gate.wait() })
        let started = Date()
        #expect(audit.note(host: "slow.example", port: 443))
        #expect(Date().timeIntervalSince(started) < 1)
        gate.signal()
    }

    @Test func proxyWritesOneRowPerDialedHost() throws {
        let rows = Rows()
        let peers = Peers()
        let answer = try #require(EgressDestinationCheckTests.candidateV4("93.184.216.34", port: 443))
        let proxy = EgressProxy(
            policy: .publicHTTPS, grants: nil, record: { _ in },
            allowed: EgressAllowedAudit(workspace: "W1", runtime: "R1", write: rows.append),
            resolve: { _, _ in [answer] }, connect: { _ in peers.make() })
        let port = try proxy.start().get()
        defer {
            proxy.stop()
            peers.closeAll()
        }
        for _ in 0..<3 {
            #expect(connectAnswer(port: port, request: "CONNECT example.com:443 HTTP/1.1\r\n\r\n").hasPrefix("HTTP/1.1 200"))
        }
        #expect(connectAnswer(port: port, request: "CONNECT example.org:443 HTTP/1.1\r\n\r\n").hasPrefix("HTTP/1.1 200"))
        rows.await(2)
        usleep(50_000)
        #expect(rows.all.map(\.subject) == ["example.com", "example.org"])
        #expect(rows.all.map(\.detail) == [["port": "443"], ["port": "443"]])
    }

    @Test func refusedCallsWriteNoAllowedRow() throws {
        let rows = Rows()
        let proxy = EgressProxy(
            policy: .publicHTTPS, grants: nil, record: { _ in },
            allowed: EgressAllowedAudit(workspace: "W1", runtime: "R1", write: rows.append),
            resolve: { _, _ in [] })
        let port = try proxy.start().get()
        defer { proxy.stop() }
        // Not allowed by policy, then allowed but unresolvable.
        #expect(connectAnswer(port: port, request: "CONNECT example.com:22 HTTP/1.1\r\n\r\n").hasPrefix("HTTP/1.1 403"))
        #expect(connectAnswer(port: port, request: "CONNECT example.com:443 HTTP/1.1\r\n\r\n").hasPrefix("HTTP/1.1 403"))
        usleep(100_000)
        #expect(rows.all.isEmpty)
    }
}

private final class Rows: Sendable {
    private let rows = Mutex<[AuditEvent]>([])
    var all: [AuditEvent] { rows.withLock { $0 } }
    var append: @Sendable (AuditEvent) -> Void { { event in self.rows.withLock { $0.append(event) } } }

    func await(_ count: Int) {
        let deadline = Date().addingTimeInterval(10)
        while all.count < count, Date() < deadline { usleep(10_000) }
    }
}

/// Stands in for upstream: each dial is one end of a socket pair; the
/// other end is kept open until the test ends.
private final class Peers: Sendable {
    private let held = Mutex<[Int32]>([])

    func make() -> Int32? {
        var pair: [Int32] = [-1, -1]
        #if canImport(Darwin)
        let made = socketpair(AF_UNIX, SOCK_STREAM, 0, &pair)
        #else
        let made = socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &pair)
        #endif
        guard made == 0 else { return nil }
        held.withLock { $0.append(pair[1]) }
        return pair[0]
    }

    func closeAll() {
        for fd in held.withLock({ $0 }) { close(fd) }
    }
}

/// Sends `request` and returns what the proxy answered up to the end of
/// its response head (or until it closes, or 10 s pass).
private func connectAnswer(port: Int, request: String) -> String {
    let fd = EgressDestinationCheckTests.streamSocket()
    guard fd >= 0 else { return "" }
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(UInt16(port)).bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let connected = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connected == 0 else { return "" }
    let bytes = Array(request.utf8)
    guard bytes.withUnsafeBytes({ send(fd, $0.baseAddress, $0.count, 0) }) == bytes.count else { return "" }
    var collected = [UInt8]()
    var buffer = [UInt8](repeating: 0, count: 4096)
    let deadline = Date().addingTimeInterval(10)
    while Date() < deadline, String(decoding: collected, as: UTF8.self).contains("\r\n\r\n") == false {
        var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&item, 1, 200) > 0 else { continue }
        let count = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
        if count <= 0 { break }
        collected.append(contentsOf: buffer[..<count])
    }
    return String(decoding: collected, as: UTF8.self)
}
