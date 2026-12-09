import Testing
@testable import RVIsolation

/// Box-first 7.4: the local ports the Mac cage reaches, listed at start.
@Suite("CageLocalPorts")
struct CageLocalPortsTests {
    /// `netstat -an -p tcp` on macOS 15, trimmed.
    static let netstat = """
        Active Internet connections (including servers)
        Proto Recv-Q Send-Q  Local Address          Foreign Address        (state)
        tcp4       0      0  127.0.0.1.5432         *.*                    LISTEN
        tcp6       0      0  ::1.5432               *.*                    LISTEN
        tcp46      0      0  *.3000                 *.*                    LISTEN
        tcp4       0      0  127.0.0.1.9229         *.*                    LISTEN
        tcp4       0      0  192.168.1.20.8080      *.*                    LISTEN
        tcp6       0      0  fe80::1%lo0.631        *.*                    LISTEN
        tcp4       0      0  127.0.0.1.52114        127.0.0.1.5432         ESTABLISHED
        tcp4       0      0  10.0.0.2.443           17.1.2.3.51515         TIME_WAIT
        udp4       0      0  *.5353                 *.*
        """

    @Test func readsTheListeningRowsOnly() {
        let listeners = CageLocalPorts.listeners(netstat: Self.netstat)
        #expect(listeners == [
            .init(address: "127.0.0.1", port: 5432),
            .init(address: "::1", port: 5432),
            .init(address: "*", port: 3000),
            .init(address: "127.0.0.1", port: 9229),
            .init(address: "192.168.1.20", port: 8080),
            .init(address: "fe80::1%lo0", port: 631),
        ])
    }

    /// The cage connects to `localhost` only: a LAN-only listener is out
    /// of reach, loopback and every-address listeners are in reach.
    @Test func reachableIsLoopbackOrEveryAddress() {
        let ports = CageLocalPorts.reachablePorts(CageLocalPorts.listeners(netstat: Self.netstat))
        #expect(ports == [3000, 5432, 9229])
    }

    @Test func rvsOwnPortsCanBeLeftOut() {
        let ports = CageLocalPorts.reachablePorts(
            CageLocalPorts.listeners(netstat: Self.netstat), excluding: [3000])
        #expect(ports == [5432, 9229])
    }

    @Test func unreadableRowsAreSkipped() {
        let junk = "tcp4 0 0 nodot *.* LISTEN\ntcp4 0 0 127.0.0.1.notaport *.* LISTEN\ntcp4 0 0 127.0.0.1.0 *.* LISTEN\n"
        #expect(CageLocalPorts.listeners(netstat: junk).isEmpty)
        #expect(CageLocalPorts.listeners(netstat: "").isEmpty)
    }

    @Test func wellKnownPortsAreNamed() {
        #expect(CageLocalPorts.kind(of: 5432) == .database("PostgreSQL"))
        #expect(CageLocalPorts.kind(of: 6379) == .database("Redis"))
        #expect(CageLocalPorts.kind(of: 9229) == .debugger("Node inspector"))
        #expect(CageLocalPorts.kind(of: 9222) == .debugger("Chrome DevTools"))
        #expect(CageLocalPorts.kind(of: 2375) == .control("Docker API"))
        #expect(CageLocalPorts.kind(of: 3000) == .other)
    }

    @Test func noPortsSayNothing() {
        #expect(CageLocalPorts.summary(ports: []) == nil)
    }

    @Test func flaggedPortsComeFirstAndAreNamed() throws {
        let summary = try #require(CageLocalPorts.summary(ports: [3000, 9229, 5432]))
        #expect(summary.flagged)
        #expect(summary.text
            == "the cage reaches 3 ports on this Mac: 5432 (PostgreSQL, database), 9229 (Node inspector, debugger), 3000")
    }

    @Test func plainPortsAreNotFlagged() throws {
        let summary = try #require(CageLocalPorts.summary(ports: [5173]))
        #expect(summary.flagged == false)
        #expect(summary.text == "the cage reaches 1 port on this Mac: 5173")
    }

    /// One line, however many ports: flagged ones always named, the rest
    /// counted.
    @Test func manyPortsStayOneLine() throws {
        let summary = try #require(CageLocalPorts.summary(
            ports: [3000, 3001, 3002, 3003, 3004, 3005, 3006, 6379], limit: 3))
        #expect(summary.text
            == "the cage reaches 8 ports on this Mac: 6379 (Redis, database), 3000, 3001 and 5 more")
        #expect(summary.text.contains("\n") == false)
    }

    @Test func duplicatePortsCountOnce() throws {
        let summary = try #require(CageLocalPorts.summary(ports: [8080, 8080]))
        #expect(summary.text == "the cage reaches 1 port on this Mac: 8080")
    }
}
