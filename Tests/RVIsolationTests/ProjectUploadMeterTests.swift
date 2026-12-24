#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVIPC
import Synchronization
import Testing
@testable import RVEgress
@testable import RVIsolation
@testable import RVSecrets

/// Plan piece 4.5 at the proxy: bytes a project's boxes relay toward a host
/// rv hasn't seen are counted per project per host, small uploads pass and
/// are logged, and past the threshold rv asks once through the approval
/// surface the gateway uses.
@Suite("Project upload meter")
struct ProjectUploadMeterTests {
    final class Lines: Sendable {
        private let box = Mutex<[ProjectUploadMeter.Line]>([])
        var all: [ProjectUploadMeter.Line] { box.withLock { $0 } }
        func add(_ line: ProjectUploadMeter.Line) { box.withLock { $0.append(line) } }
    }

    static let fast = GatewayApprovalTiming(wait: 0.15, poll: 0.01, maximumWaiting: 4)

    private func meter(threshold: Int = 1000, lines: Lines) -> ProjectUploadMeter {
        ProjectUploadMeter(threshold: threshold, timing: Self.fast, log: { lines.add($0) })
    }

    @Test func smallUploadsPassAndAreLoggedOnce() throws {
        let park = try ParkHarness()
        defer { park.cleanup() }
        let lines = Lines()
        let meter = meter(lines: lines)
        let approver = park.session.secretRequestApprover()
        #expect(meter.admit(host: "Paste.Example", bytes: 400, approver: approver))
        #expect(meter.admit(host: "paste.example", bytes: 400, approver: approver))
        #expect(meter.sent(to: "paste.example") == 800)
        #expect(lines.all == [.counting(host: "paste.example", total: 400)])
        #expect(park.backend.snapshot.creates.isEmpty)
    }

    @Test func knownDeveloperHostsAreNotCounted() throws {
        let lines = Lines()
        let meter = meter(lines: lines)
        #expect(meter.admit(host: "api.github.com", bytes: 10_000_000, approver: nil))
        #expect(meter.admit(host: "registry.npmjs.org", bytes: 10_000_000, approver: nil))
        #expect(meter.sent(to: "api.github.com") == 0)
        #expect(lines.all.isEmpty)
    }

    @Test func pastTheThresholdItAsksOnceAndAYesHoldsForTheProject() throws {
        let park = try ParkHarness()
        defer { park.cleanup() }
        park.backend.authorizeAll()
        let lines = Lines()
        let meter = meter(lines: lines)
        let approver = park.session.secretRequestApprover()
        #expect(meter.admit(host: "paste.example", bytes: 900, approver: approver))
        #expect(meter.admit(host: "paste.example", bytes: 200, approver: approver))
        let asked = try #require(park.backend.snapshot.creates.first)
        guard case .secretRequest(let action) = asked.action else {
            Issue.record("expected the ask in the approval surface's shape")
            return
        }
        #expect(action.host == "paste.example")
        #expect(action.operationHeaders.first?.value.contains("hasn't seen") == true)
        #expect(asked.reason == .mandatoryHuman)
        // Another runtime of the same project: no second ask.
        let other = try ParkHarness()
        defer { other.cleanup() }
        #expect(meter.admit(host: "paste.example", bytes: 5_000_000, approver: other.session.secretRequestApprover()))
        #expect(park.backend.snapshot.creates.count == 1)
        #expect(other.backend.snapshot.creates.isEmpty)
        #expect(lines.all.contains(.allowed(host: "paste.example")))
        // Another host counts on its own.
        #expect(meter.admit(host: "upload.example", bytes: 900, approver: approver))
    }

    @Test func aNoRefusesThatHostFromThenOn() throws {
        let park = try ParkHarness()
        defer { park.cleanup() }
        park.backend.setStatusDefault(.denied)
        let lines = Lines()
        let meter = meter(lines: lines)
        let approver = park.session.secretRequestApprover()
        #expect(meter.admit(host: "paste.example", bytes: 2000, approver: approver) == false)
        #expect(meter.admit(host: "paste.example", bytes: 1, approver: approver) == false)
        #expect(park.backend.snapshot.creates.count == 1)
        #expect(lines.all.contains(.refused(host: "paste.example")))
    }

    @Test func aPendingAskClosesTheRequestAndTheNextWritePicksUpTheAnswer() throws {
        let park = try ParkHarness()
        defer { park.cleanup() }
        let lines = Lines()
        let meter = meter(lines: lines)
        let approver = park.session.secretRequestApprover()
        #expect(meter.admit(host: "paste.example", bytes: 2000, approver: approver) == false)
        #expect(meter.admit(host: "paste.example", bytes: 10, approver: approver) == false)
        #expect(park.backend.snapshot.creates.count == 1, "asked once, not per write")
        park.backend.authorizeAll()
        #expect(meter.admit(host: "paste.example", bytes: 10, approver: approver))
        #expect(park.backend.snapshot.creates.count == 1)
    }

    @Test func withNoOneToAskTheWriteIsRefusedAndTheNextOneAsksAgain() throws {
        let lines = Lines()
        let meter = meter(lines: lines)
        #expect(meter.admit(host: "paste.example", bytes: 2000, approver: nil) == false)
        #expect(lines.all.contains(.unavailable(host: "paste.example")))
        let park = try ParkHarness()
        defer { park.cleanup() }
        park.backend.authorizeAll()
        #expect(meter.admit(host: "paste.example", bytes: 1, approver: park.session.secretRequestApprover()))
        #expect(park.backend.snapshot.creates.count == 1)
    }

    @Test func anExpiredAskIsWithdrawnNotRefused() throws {
        let park = try ParkHarness()
        defer { park.cleanup() }
        park.backend.setStatusDefault(.expired)
        let meter = meter(lines: Lines())
        let approver = park.session.secretRequestApprover()
        #expect(meter.admit(host: "paste.example", bytes: 2000, approver: approver) == false)
        park.backend.authorizeAll()
        #expect(meter.admit(host: "paste.example", bytes: 1, approver: approver))
        #expect(park.backend.snapshot.creates.count == 2)
    }

    /// Uploads spread over many sites, each under its own limit, ask once
    /// past the project's budget; a yes leaves the per-site asks.
    @Test func manySmallSitesAskOnceAboutNewHosts() throws {
        let park = try ParkHarness()
        defer { park.cleanup() }
        park.backend.authorizeAll()
        let lines = Lines()
        let meter = ProjectUploadMeter(threshold: 1000, budget: 1500, timing: Self.fast, log: { lines.add($0) })
        let approver = park.session.secretRequestApprover()
        #expect(meter.admit(host: "a.one.example", bytes: 900, approver: approver))
        #expect(meter.admit(host: "b.one.example", bytes: 50, approver: approver), "one site, one count")
        #expect(meter.sent(to: "c.one.example") == 950)
        #expect(meter.admit(host: "two.example", bytes: 900, approver: approver))
        let asked = try #require(park.backend.snapshot.creates.first)
        guard case .secretRequest(let action) = asked.action else {
            Issue.record("expected the ask in the approval surface's shape")
            return
        }
        #expect(action.operationHeaders.first?.value.contains("in all") == true)
        #expect(lines.all.contains(.askedAll(host: "two.example", total: 1850)))
        #expect(lines.all.contains(.allowed(host: UnknownHostUploadMeter.allSites)))
        #expect(meter.admit(host: "three.example", bytes: 900, approver: approver))
        #expect(park.backend.snapshot.creates.count == 1)
    }

    // MARK: Through the proxy

    @Test func theProxyCountsRelayedBytesAndHoldsTheWriteThatCrosses() throws {
        let park = try ParkHarness()
        defer { park.cleanup() }
        let lines = Lines()
        let meter = meter(threshold: 1000, lines: lines)
        let upstreams = UpstreamPairs()
        let proxy = EgressProxy(
            policy: .publicHTTPS, grants: nil, record: { _ in }, upload: meter,
            resolve: { _, port in [uploadTestCandidate(port: port)] },
            connect: { _ in upstreams.make() })
        proxy.bindUploadApprover(try #require(park.session.secretRequestApprover()))
        let port = try proxy.start().get()
        defer { proxy.stop() }

        // Small writes pass and reach the host.
        let client = try #require(uploadTestTunnel(port: port, host: "paste.example"))
        defer { close(client) }
        let upstream = try #require(upstreams.take())
        defer { close(upstream) }
        #expect(uploadTestSend(client, count: 600))
        #expect(uploadTestReceive(upstream, atLeast: 600).count == 600)
        // The write that crosses 1000 bytes is held, asked about, and (no
        // answer within the wait) the tunnel closes without forwarding it.
        #expect(uploadTestSend(client, count: 600))
        #expect(uploadTestReceive(upstream, atLeast: 1, seconds: 1).isEmpty)
        #expect(park.backend.snapshot.creates.count == 1)
        #expect(meter.sent(to: "paste.example") == 1200)

        // Once the user says yes, a new tunnel to the host goes through.
        park.backend.authorizeAll()
        let again = try #require(uploadTestTunnel(port: port, host: "paste.example"))
        defer { close(again) }
        let upstreamAgain = try #require(upstreams.take())
        defer { close(upstreamAgain) }
        #expect(uploadTestSend(again, count: 5000))
        #expect(uploadTestReceive(upstreamAgain, atLeast: 5000).count == 5000)
        #expect(park.backend.snapshot.creates.count == 1)
    }

    @Test func theProxyDoesNotCountKnownDeveloperHosts() throws {
        let meter = meter(threshold: 1000, lines: Lines())
        let upstreams = UpstreamPairs()
        let proxy = EgressProxy(
            policy: .publicHTTPS, grants: nil, record: { _ in }, upload: meter,
            resolve: { _, port in [uploadTestCandidate(port: port)] },
            connect: { _ in upstreams.make() })
        let port = try proxy.start().get()
        defer { proxy.stop() }
        let client = try #require(uploadTestTunnel(port: port, host: "uploads.github.com"))
        defer { close(client) }
        let upstream = try #require(upstreams.take())
        defer { close(upstream) }
        #expect(uploadTestSend(client, count: 4000))
        #expect(uploadTestReceive(upstream, atLeast: 4000).count == 4000)
        #expect(meter.sent(to: "uploads.github.com") == 0)
    }
}

/// Upstream ends handed to the proxy's connector; the test keeps the peers.
final class UpstreamPairs: Sendable {
    private let peers = Mutex<[Int32]>([])

    func make() -> Int32? {
        var fds: [Int32] = [-1, -1]
        #if canImport(Darwin)
        let type = SOCK_STREAM
        #else
        let type = Int32(SOCK_STREAM.rawValue)
        #endif
        guard socketpair(AF_UNIX, type, 0, &fds) == 0 else { return nil }
        peers.withLock { $0.append(fds[1]) }
        return fds[0]
    }

    func take(seconds: TimeInterval = 3) -> Int32? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let fd = peers.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { return fd }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return nil
    }
}

private func uploadTestCandidate(port: Int) -> EgressDialCandidate {
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(UInt16(port)).bigEndian
    _ = inet_pton(AF_INET, "93.184.216.34", &addr.sin_addr)
    var storage = sockaddr_storage()
    withUnsafeBytes(of: &addr) { raw in
        withUnsafeMutableBytes(of: &storage) { $0.copyMemory(from: raw) }
    }
    #if canImport(Darwin)
    let socktype: Int32 = SOCK_STREAM
    #else
    let socktype = Int32(SOCK_STREAM.rawValue)
    #endif
    return EgressDialCandidate(
        family: AF_INET, socktype: socktype, proto: Int32(IPPROTO_TCP), address: storage,
        length: socklen_t(MemoryLayout<sockaddr_in>.size))
}

/// Opens a CONNECT tunnel through the proxy and reads its 200.
private func uploadTestTunnel(port: Int, host: String) -> Int32? {
    #if canImport(Darwin)
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    #else
    let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    #endif
    guard fd >= 0 else { return nil }
    #if canImport(Darwin)
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    #endif
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(UInt16(port)).bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let connected: Int32 = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connected == 0, uploadTestSendBytes(fd, Array("CONNECT \(host):443 HTTP/1.1\r\nHost: \(host):443\r\n\r\n".utf8))
    else {
        close(fd)
        return nil
    }
    let expected = "HTTP/1.1 200 Connection established\r\n\r\n"
    let reply = uploadTestReceive(fd, atLeast: expected.utf8.count)
    guard String(decoding: reply, as: UTF8.self) == expected else {
        close(fd)
        return nil
    }
    return fd
}

private func uploadTestSend(_ fd: Int32, count: Int) -> Bool {
    uploadTestSendBytes(fd, [UInt8](repeating: 0x41, count: count))
}

private func uploadTestSendBytes(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
    #if canImport(Darwin)
    let flags: Int32 = 0  // no MSG_NOSIGNAL on Darwin: SO_NOSIGPIPE is set on the socket
    #else
    let flags = Int32(MSG_NOSIGNAL)
    #endif
    var offset = 0
    while offset < bytes.count {
        let written = bytes.withUnsafeBytes { pointer -> Int in
            guard let base = pointer.baseAddress else { return -1 }
            return send(fd, base.advanced(by: offset), bytes.count - offset, flags)
        }
        if written <= 0 { return false }
        offset += written
    }
    return true
}

/// Reads until `atLeast` bytes arrived, the peer closed, or the deadline.
private func uploadTestReceive(_ fd: Int32, atLeast: Int, seconds: TimeInterval = 3) -> [UInt8] {
    var collected = [UInt8]()
    var buffer = [UInt8](repeating: 0, count: 8192)
    let deadline = Date().addingTimeInterval(seconds)
    while collected.count < atLeast, Date() < deadline {
        var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&item, 1, 50) > 0 else { continue }
        let count = buffer.withUnsafeMutableBytes { pointer -> Int in
            guard let base = pointer.baseAddress else { return -1 }
            return recv(fd, base, min(pointer.count, atLeast - collected.count), 0)
        }
        if count <= 0 { break }
        collected.append(contentsOf: buffer[..<count])
    }
    return collected
}
