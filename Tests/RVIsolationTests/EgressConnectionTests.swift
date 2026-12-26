#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation
import RVDomain
import RVIsolationCore
import Synchronization
import Testing
@testable import RVEgress

/// Many connections at once through one proxy: each is served on its own
/// thread, the cap refuses the rest with a clear answer, and every socket and
/// slot comes back however the connection ends.
@Suite(.timeLimit(.minutes(2))) struct EgressConnectionTests {
    // MARK: Served at once

    /// Every request waits in the resolver until all of them are there, so
    /// this passes only when all are served at the same time. GCD's pool
    /// adds about one thread a second here and would never gather them.
    @Test func connectionsAreServedAtOnceNotOnAPool() throws {
        let count = 60
        let arrived = Mutex(0)
        let gathered = DispatchSemaphore(value: 0)
        let complete = Mutex(0)
        let proxy = Self.proxy(resolve: { _, _ in
            if arrived.withLock({ $0 += 1; return $0 }) == count {
                for _ in 0..<count { gathered.signal() }
            }
            if gathered.wait(timeout: .now() + 20) == .success { complete.withLock { $0 += 1 } }
            return []
        })
        let port = try proxy.start().get()
        defer { proxy.stop() }
        let clients = try (0..<count).map { _ in try TestSocket.connect(port: port) }
        for client in clients { client.send("CONNECT a.example.com:443 HTTP/1.1\r\n\r\n") }
        for client in clients { #expect(client.readToEnd().contains("HTTP/1.1 403")) }
        #expect(complete.withLock { $0 } == count)
    }

    /// Open relays hold no pool thread either: all of these carry bytes while all are open.
    @Test func openTunnelsAllCarryBytes() throws {
        let upstream = try TestUpstream { $0.echo() }
        let proxy = Self.proxy()
        let port = try proxy.start().get()
        defer { proxy.stop() }
        let tunnels = try (0..<40).map { _ in try Self.tunnel(port: port, to: upstream) }
        for tunnel in tunnels { tunnel.send("ping") }
        for tunnel in tunnels { #expect(tunnel.read(4) == Array("ping".utf8)) }
        #expect(proxy.connections.inUse == 40)
        for tunnel in tunnels { tunnel.end() }
        #expect(Self.settles(proxy))
    }

    // MARK: The cap

    @Test func pastTheCapIsRefusedWithoutDialingAndAFreedSlotServesAgain() throws {
        let upstream = try TestUpstream { $0.echo() }
        let denials = Mutex<[EgressProxyDenial]>([])
        let dials = Mutex(0)
        let proxy = Self.proxy(
            slots: EgressConnectionSlots(limit: 2, refusalLimit: 1),
            record: { denial in denials.withLock { $0.append(denial) } },
            connect: { candidate in
                dials.withLock { $0 += 1 }
                return EgressProxy.connectCandidate(candidate)
            })
        let port = try proxy.start().get()
        defer { proxy.stop() }
        let first = try Self.tunnel(port: port, to: upstream)
        let second = try Self.tunnel(port: port, to: upstream)

        let third = try TestSocket.connect(port: port)
        third.send("CONNECT 127.0.0.1:\(upstream.port) HTTP/1.1\r\n\r\n")
        let refusal = third.readToEnd()
        #expect(refusal.hasPrefix("HTTP/1.1 503 Service Unavailable\r\n"))
        #expect(refusal.contains("\"reason\":\"too-many-connections\""))
        #expect(dials.withLock { $0 } == 2)
        #expect(denials.withLock { $0.map(\.reason) } == [.tooManyConnections])

        // The two already open are untouched.
        second.send("ping")
        #expect(second.read(4) == Array("ping".utf8))

        first.end()
        #expect(Self.waits { proxy.connections.inUse == 1 })
        let fourth = try Self.tunnel(port: port, to: upstream)
        fourth.send("ping")
        #expect(fourth.read(4) == Array("ping".utf8))
        extendLifetime(second)
    }

    /// The cap is the last check: it never answers in place of a policy or credential denial.
    @Test func theCapDoesNotReplacePolicyDenials() throws {
        let slots = EgressConnectionSlots(limit: 0, refusalLimit: 1)
        let open = Self.proxy(slots: slots)
        let port = try open.start().get()
        defer { open.stop() }
        let refused = try TestSocket.connect(port: port)
        refused.send("CONNECT 10.0.0.1:443 HTTP/1.1\r\n\r\n")
        #expect(refused.readToEnd().contains("\"reason\":\"denied-policy\""))

        let credentialed = Self.proxy(grants: [:], slots: EgressConnectionSlots(limit: 0, refusalLimit: 1))
        let credentialedPort = try credentialed.start().get()
        defer { credentialed.stop() }
        let unknown = try TestSocket.connect(port: credentialedPort)
        unknown.send("CONNECT a.example.com:443 HTTP/1.1\r\n\r\n")
        #expect(unknown.readToEnd().hasPrefix("HTTP/1.1 407"))
    }

    @Test func slotsCountServiceThenRefusalsThenNone() {
        var slots = EgressSlotCount(limit: 1, refusalLimit: 1)
        let taken = [slots.take(), slots.take(), slots.take()]
        #expect(taken == [.service, .refusal, .none])
        slots.give(.none)
        #expect(slots.service == 1 && slots.refusal == 1)
        slots.give(.service)
        let again = slots.take()
        #expect(again == .service)
        slots.give(.service)
        slots.give(.refusal)
        #expect(slots == EgressSlotCount(limit: 1, refusalLimit: 1))
    }

    @Test(arguments: [(256, 64), (1024, 256), (1_000_000, 256), (0, 1)])
    func theCapLeavesHalfTheDescriptors(_ openFiles: Int, _ limit: Int) {
        #expect(EgressConnectionSlots.limit(openFiles: openFiles) == limit)
    }

    // MARK: Every ending

    /// The client ends its side first; what the upstream sends after that,
    /// up to its own end, still arrives whole.
    @Test func aHalfClosedClientGetsTheWholeAnswer() throws {
        let size = 2 << 20
        let upstream = try TestUpstream { peer in
            _ = peer.readToEnd()
            peer.send(bytes: [UInt8](repeating: 7, count: size))
        }
        let proxy = Self.proxy()
        let port = try proxy.start().get()
        defer { proxy.stop() }
        let client = try Self.tunnel(port: port, to: upstream)
        client.send("request")
        client.endWriting()
        // The answer is all in socket buffers, with its end, before it is read.
        usleep(200_000)
        #expect(client.read(size + 1).count == size)
        #expect(Self.settles(proxy))
        extendLifetime(client)
    }

    @Test func anUpstreamResetEndsTheTunnelWhileTheClientStaysOpen() throws {
        let upstream = try TestUpstream { peer in
            _ = peer.read(4)
            peer.reset()
        }
        let proxy = Self.proxy()
        let port = try proxy.start().get()
        defer { proxy.stop() }
        let client = try Self.tunnel(port: port, to: upstream)
        client.send("ping")
        #expect(client.readToEnd().isEmpty)
        #expect(Self.settles(proxy))
        extendLifetime(client)
    }

    @Test func aClientGoneMidStreamEndsTheTunnel() throws {
        let upstream = try TestUpstream { $0.sendUntilCut() }
        let proxy = Self.proxy()
        let port = try proxy.start().get()
        defer { proxy.stop() }
        let client = try Self.tunnel(port: port, to: upstream)
        #expect(client.read(100_000).count == 100_000)
        client.reset()
        #expect(Self.settles(proxy))
    }

    /// Idle tunnels and one whose client never reads all end with the proxy.
    @Test func stopEndsOpenTunnelsEvenOneBlockedOnItsClient() throws {
        let echo = try TestUpstream { $0.echo() }
        let flood = try TestUpstream { $0.sendUntilCut() }
        let proxy = Self.proxy()
        let port = try proxy.start().get()
        defer { proxy.stop() }
        var tunnels = try (0..<4).map { _ in try Self.tunnel(port: port, to: echo) }
        tunnels.append(try Self.tunnel(port: port, to: flood))
        #expect(flood.stalled())
        #expect(proxy.connections.inUse == 5)
        proxy.stop()
        #expect(Self.settles(proxy))
        extendLifetime(tunnels)
    }

    // MARK: Lookups

    /// A burst past the lookup budget waits its turn instead of failing.
    // MARK: No thread to be had

    /// Threads run out one step later each time: accepting, serving, relaying.
    /// The connection ends and its slot and sockets come back.
    @Test(arguments: [1, 2]) func aConnectionThatGetsNoThreadIsClosedAndFreed(threads: Int) throws {
        let upstream = try TestUpstream { $0.echo() }
        let left = Mutex(threads)
        let slots = EgressConnectionSlots(limit: 4) { work in
            left.withLock { $0 -= 1; return $0 >= 0 } && EgressThread.start(work)
        }
        let proxy = Self.proxy(slots: slots)
        let port = try proxy.start().get()
        defer { proxy.stop() }
        let client = try TestSocket.connect(port: port)
        client.send("CONNECT 127.0.0.1:\(upstream.port) HTTP/1.1\r\n\r\n")
        let answer = client.readToEnd()
        #expect(answer.contains(threads == 1 ? "too-many-connections" : "HTTP/1.1 200"))
        #expect(Self.settles(proxy))
        left.withLock { $0 = 100 }
        let next = try Self.tunnel(port: port, to: upstream)
        next.send("ping")
        #expect(next.read(4) == Array("ping".utf8))
        next.end()
    }

    @Test func aProxyWithNoThreadToAcceptOnDoesNotStart() {
        let proxy = Self.proxy(slots: EgressConnectionSlots(limit: 4) { _ in false })
        #expect(proxy.start() == .failure(.threadFailed))
        #expect(proxy.port == 0)
    }

    @Test func aLookupThatGetsNoThreadGivesItsSlotBack() {
        let budget = EgressResolverBudget(limit: 1)
        let answer = EgressProxy.resolveWithDeadline(
            host: "a.example.com", port: 443, timeout: .seconds(5), budget: budget, startThread: { _ in false },
            resolve: { _, _ in [] })
        #expect(answer.isEmpty)
        #expect(budget.acquire())
    }

    @Test func aSpentLookupBudgetIsWaitedForInsideTheDeadline() {
        let budget = EgressResolverBudget(limit: 2, parent: EgressResolverBudget(limit: 1))
        let running = Mutex((now: 0, most: 0))
        let answered = Mutex(0)
        let done = DispatchGroup()
        for _ in 0..<12 {
            done.enter()
            Thread.detachNewThread {
                let answer = EgressProxy.resolveWithDeadline(
                    host: "a.example", port: 443, timeout: .seconds(20), budget: budget,
                    resolve: { _, _ in
                        running.withLock { $0.now += 1; $0.most = max($0.most, $0.now) }
                        usleep(5_000)
                        running.withLock { $0.now -= 1 }
                        return [Self.anyCandidate]
                    })
                if answer.count == 1 { answered.withLock { $0 += 1 } }
                done.leave()
            }
        }
        #expect(done.wait(timeout: .now() + 30) == .success)
        #expect(answered.withLock { $0 } == 12)
        #expect(running.withLock { $0.most } == 1)
    }

    // MARK: Helpers

    private static let anyCandidate = EgressDialCandidate(
        family: AF_INET, socktype: 0, proto: 0, address: sockaddr_storage(), length: 0)

    private static func proxy(
        grants: [EgressProxyCredential: EgressGrant]? = nil,
        slots: EgressConnectionSlots = EgressConnectionSlots(limit: 256),
        record: @escaping @Sendable (EgressProxyDenial) -> Void = { _ in },
        resolve: (@Sendable (String, Int) -> [EgressDialCandidate])? = nil,
        connect: (@Sendable (EgressDialCandidate) -> Int32?)? = nil
    ) -> EgressProxy {
        EgressProxy(
            policy: .publicHTTPS, grants: grants, record: record, connections: slots, resolve: resolve, connect: connect)
    }

    private static func tunnel(port: Int, to upstream: TestUpstream) throws -> TestSocket {
        let client = try TestSocket.connect(port: port)
        client.send("CONNECT 127.0.0.1:\(upstream.port) HTTP/1.1\r\n\r\n")
        let established = Array("HTTP/1.1 200 Connection established\r\n\r\n".utf8)
        try #require(client.read(established.count) == established)
        return client
    }

    /// A slot is given back only once both sockets are closed and the threads are ending.
    private static func settles(_ proxy: EgressProxy) -> Bool {
        waits { proxy.connections.inUse == 0 }
    }

    private static func waits(_ condition: () -> Bool) -> Bool {
        for _ in 0..<1000 {
            if condition() { return true }
            usleep(20_000)
        }
        return false
    }
}

/// One blocking loopback socket; reads give up after 30 seconds. Closed when released.
private final class TestSocket: Sendable {
    let fd: Int32

    init(_ fd: Int32) {
        self.fd = fd
        var limit = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        #if canImport(Darwin)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
    }

    deinit { close(fd) }

    static func stream() -> Int32 {
        #if canImport(Darwin)
        socket(AF_INET, SOCK_STREAM, 0)
        #else
        socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
    }

    static func address(port: Int) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port)).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }

    static func connect(port: Int) throws -> TestSocket {
        let client = TestSocket(stream())
        var address = address(port: port)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                #if canImport(Darwin)
                Darwin.connect(client.fd, pointer, socklen_t(MemoryLayout<sockaddr_in>.size))
                #else
                Glibc.connect(client.fd, pointer, socklen_t(MemoryLayout<sockaddr_in>.size))
                #endif
            }
        }
        try #require(result == 0)
        return client
    }

    func send(_ text: String) { send(bytes: Array(text.utf8)) }

    /// False once the peer is gone.
    @discardableResult
    func send(bytes: [UInt8], progress: (Int) -> Void = { _ in }) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let sent = bytes[offset...].withUnsafeBytes { raw in
                #if canImport(Darwin)
                Darwin.send(fd, raw.baseAddress, raw.count, 0)
                #else
                Glibc.send(fd, raw.baseAddress, raw.count, Int32(MSG_NOSIGNAL))
                #endif
            }
            guard sent > 0 else { return false }
            offset += sent
            progress(sent)
        }
        return true
    }

    /// Up to `count` bytes; fewer at the end of the stream or an error.
    func read(_ count: Int) -> [UInt8] {
        var collected = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while collected.count < count {
            let wanted = min(buffer.count, count - collected.count)
            let got = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, wanted, 0) }
            guard got > 0 else { break }
            collected += buffer[..<got]
        }
        return collected
    }

    func readToEnd() -> String { String(decoding: read(.max), as: UTF8.self) }

    func echo() {
        while true {
            let bytes = read(1)
            guard bytes.isEmpty == false, send(bytes: bytes) else { return }
        }
    }

    func sendUntilCut(progress: (Int) -> Void = { _ in }) {
        while send(bytes: [UInt8](repeating: 1, count: 65_536), progress: progress) {}
    }

    func endWriting() { shutdown(fd, Int32(SHUT_WR)) }

    func end() { shutdown(fd, Int32(SHUT_RDWR)) }

    /// Drops the connection with a reset, as a crashed peer does.
    func reset() {
        var abort = linger(l_onoff: 1, l_linger: 0)
        setsockopt(fd, SOL_SOCKET, SO_LINGER, &abort, socklen_t(MemoryLayout<linger>.size))
        // Another socket takes the number, so `deinit` closes only ours.
        let spare = Self.stream()
        dup2(spare, fd)
        close(spare)
    }
}

/// Accepts loopback connections and hands each to `serve` on its own thread.
private final class TestUpstream: Sendable {
    let port: Int
    private let listener: Int32
    private let sent: SentBytes

    final class SentBytes: Sendable {
        let count = Mutex(0)
    }

    init(serve: @escaping @Sendable (TestPeer) -> Void) throws {
        let fd = TestSocket.stream()
        var address = TestSocket.address(port: 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ready = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                bind(fd, pointer, length) == 0 && listen(fd, 128) == 0 && getsockname(fd, pointer, &length) == 0
            }
        }
        try #require(ready)
        let sent = SentBytes()
        listener = fd
        port = Int(UInt16(bigEndian: address.sin_port))
        self.sent = sent
        Thread.detachNewThread {
            while true {
                let accepted = accept(fd, nil, nil)
                guard accepted >= 0 else { return }
                let peer = TestPeer(socket: TestSocket(accepted), sent: sent)
                Thread.detachNewThread { serve(peer) }
            }
        }
    }

    deinit {
        shutdown(listener, Int32(SHUT_RDWR))
        close(listener)
    }

    /// Bytes were sent and then no more went out for half a second: every buffer up to the client is full.
    func stalled() -> Bool {
        var last = 0
        for _ in 0..<60 {
            usleep(500_000)
            let now = sent.count.withLock { $0 }
            if now > 0, now == last { return true }
            last = now
        }
        return false
    }
}

private struct TestPeer: Sendable {
    let socket: TestSocket
    let sent: TestUpstream.SentBytes

    func echo() { socket.echo() }
    func read(_ count: Int) -> [UInt8] { socket.read(count) }
    func readToEnd() -> String { socket.readToEnd() }
    func send(bytes: [UInt8]) { socket.send(bytes: bytes) }
    func reset() { socket.reset() }
    func sendUntilCut() {
        socket.sendUntilCut { count in sent.count.withLock { $0 += count } }
    }
}
