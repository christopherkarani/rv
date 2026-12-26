import Foundation
import RVDomain
import Synchronization
import Testing
@testable import RVEgress

/// rv's proxy on a machine whose one way out is another proxy
/// (`HTTPS_PROXY`), as on a cloud platform that adds keys to requests.
/// Nothing leaves this machine: the outer proxy is a listener here.
@Suite("The proxy this machine gets out through")
struct EgressOuterProxyTests {
    typealias Server = EgressOuterProxy.Server

    @Test(arguments: [
        ("http://proxy.example:3128", Server(host: "proxy.example", port: 3128, login: nil)),
        ("proxy.example:3128", Server(host: "proxy.example", port: 3128, login: nil)),
        ("HTTP://10.0.0.1:8080/", Server(host: "10.0.0.1", port: 8080, login: nil)),
        ("http://proxy.example", Server(host: "proxy.example", port: 1080, login: nil)),
        ("http://[::1]:3128", Server(host: "::1", port: 3128, login: nil)),
        ("http://me:p%40ss@proxy.example:1", Server(host: "proxy.example", port: 1, login: "Basic bWU6cEBzcw==")),
        ("http://token@proxy.example:1", Server(host: "proxy.example", port: 1, login: "Basic dG9rZW46")),
        ("socks5://proxy.example:1080", nil), ("https://proxy.example:443", nil), ("http://", nil), ("http://a b:1", nil),
    ])
    func aProxysAddressIsReadAsLibcurlReadsIt(text: String, expected: Server?) {
        #expect(EgressOuterProxy.server(text) == expected)
        #expect(EgressOuterProxy(environment: ["HTTPS_PROXY": text])?.tunnels == expected)
    }

    @Test func eachKindOfRequestHasItsOwnVariable() throws {
        #expect(EgressOuterProxy(environment: [:]) == nil)
        #expect(EgressOuterProxy(environment: ["HTTPS_PROXY": "", "NO_PROXY": "*"]) == nil)
        let tls = try #require(EgressOuterProxy(environment: ["https_proxy": "http://a.example:1", "HTTPS_PROXY": "http://b.example:2"]))
        #expect(tls.server(for: "api.example", plain: false)?.host == "a.example")
        #expect(tls.server(for: "api.example", plain: true) == nil)
        let all = try #require(EgressOuterProxy(environment: ["ALL_PROXY": "http://c.example:3", "HTTP_PROXY": "http://d.example:4"]))
        #expect(all.server(for: "api.example", plain: false)?.host == "c.example")
        #expect(all.server(for: "api.example", plain: true)?.host == "d.example")
    }

    @Test(arguments: [
        ("corp.example", "corp.example", true), ("corp.example", "git.corp.example", true),
        (".corp.example, other.example", "git.corp.example", true), ("a.example b.example", "b.example", true),
        ("*", "anything.example", true), ("corp.example", "notcorp.example", false), ("CORP.example", "corp.example", true),
        ("10.0.0.0/8,127.0.0.1", "corp.example", false), ("", "corp.example", false), (",.,", "corp.example", false),
    ])
    func anExceptionIsDialedByRvItself(list: String, name: String, excepted: Bool) throws {
        let outer = try #require(EgressOuterProxy(environment: ["HTTPS_PROXY": "http://a.example:1", "NO_PROXY": list]))
        #expect((outer.server(for: name, plain: false) == nil) == excepted)
    }

    // MARK: What rv still refuses

    private static let server = Server(host: "proxy.example", port: 3128, login: nil)

    private struct Dialed: Equatable {
        var outcome: DialOutcome
        /// How often the outer proxy was.
        var times: Int
    }

    private func dialed(_ name: String, here answer: [EgressDialCandidate]) -> Dialed {
        let dialed = Mutex(0)
        let outcome = EgressProxy.dial(
            name: name, port: 443, through: Self.server, plain: true, glance: { _, _ in answer },
            resolve: { _, _ in EgressProxy.resolveDialCandidates(host: "127.0.0.1", port: 9) },
            connect: { _ in
                dialed.withLock { $0 += 1 }
                return nil
            })
        return Dialed(outcome: outcome, times: dialed.withLock { $0 })
    }

    @Test(arguments: [
        "metadata.google.internal", "printer.local", "app.localhost", "nas.home.arpa", "metadata.goog",
        "printer", "nas.lan", "2130706433", "0x7f.1", "127.1", "a_b.example",
    ])
    func aNamePrivateByDefinitionIsNotAsked(name: String) {
        #expect(dialed(name, here: []) == Dialed(outcome: .addressFiltered, times: 0))
    }

    /// A company's own names: public to look at, private where they lead.
    @Test(arguments: ["10.1.2.3", "127.0.0.1", "169.254.169.254", "fd00::1"])
    func aNameThisMachinePlacesOffTheInternetIsNotAsked(address: String) {
        let answer = EgressProxy.resolveDialCandidates(host: address, port: 443)
        #expect(answer.isEmpty == false)
        #expect(dialed("wiki.corp.example", here: answer) == Dialed(outcome: .addressFiltered, times: 0))
        let mixed = EgressProxy.resolveDialCandidates(host: "8.8.8.8", port: 443) + answer
        #expect(dialed("wiki.corp.example", here: mixed) == Dialed(outcome: .addressFiltered, times: 0))
    }

    @Test func aPublicOrUnknownNameIsAsked() {
        #expect(dialed("api.example", here: []) == Dialed(outcome: .connectFailed, times: 1))
        let public4 = EgressProxy.resolveDialCandidates(host: "8.8.8.8", port: 443)
        #expect(dialed("api.example", here: public4) == Dialed(outcome: .connectFailed, times: 1))
    }

    // MARK: Through a listener here

    /// The outer proxy: keeps each head it is sent, then answers.
    private final class Outer: Sendable {
        private final class Heads: Sendable {
            let all = Mutex<[String]>([])
        }

        private let seen: Heads
        private let upstream: TestUpstream
        var port: Int { upstream.port }
        var asked: [String] { seen.all.withLock { $0 } }

        init(_ serve: @escaping @Sendable (TestPeer) -> Void) throws {
            let seen = Heads()
            self.seen = seen
            upstream = try TestUpstream { peer in
                var head = [UInt8]()
                while head.suffix(4) != [13, 10, 13, 10] {
                    let byte = peer.read(1)
                    guard byte.isEmpty == false else { return }
                    head += byte
                }
                seen.all.withLock { $0.append(String(decoding: head, as: UTF8.self)) }
                serve(peer)
                peer.socket.end()
            }
        }
    }

    /// rv's proxy in front of `outer`, and every reason it refused for.
    private func inner(
        _ outer: Outer, login: String = "", exceptions: String = "", policy: EgressHostPolicy = .publicHTTPS,
        refused: Refusals = Refusals()
    ) throws -> (proxy: EgressProxy, port: Int) {
        let proxy = EgressProxy(
            policy: policy, grants: nil, record: { denial in refused.all.withLock { $0.append(denial.reason) } },
            // This machine has no resolver: only addresses resolve.
            resolve: { host, port in
                host == "127.0.0.1" ? EgressProxy.resolveDialCandidates(host: host, port: port) : []
            }
        ).leaving(through: EgressOuterProxy(environment: [
            "ALL_PROXY": "http://\(login)127.0.0.1:\(outer.port)", "NO_PROXY": exceptions,
        ]))
        return (proxy, try proxy.start().get())
    }

    private final class Refusals: Sendable {
        let all = Mutex<[EgressDenialReason]>([])
    }

    private static let opened = Array("HTTP/1.1 200 OK\r\n\r\n".utf8)

    @Test func aTunnelIsAskedForByNameAndCarriesTheBytes() throws {
        let outer = try Outer { peer in
            peer.send(bytes: Self.opened)
            peer.echo()
        }
        let (proxy, port) = try inner(outer, login: "me:secret@")
        defer { proxy.stop() }
        let client = try TestSocket.connect(port: port)
        client.send("CONNECT API.example.com:443 HTTP/1.1\r\nProxy-Authorization: Bearer of-the-box\r\n\r\n")
        let established = Array("HTTP/1.1 200 Connection established\r\n\r\n".utf8)
        #expect(client.read(established.count) == established)
        client.send("ping")
        #expect(client.read(4) == Array("ping".utf8))
        #expect(outer.asked == [
            "CONNECT api.example.com:443 HTTP/1.1\r\nHost: api.example.com:443\r\nProxy-Authorization: Basic bWU6c2VjcmV0\r\n\r\n",
        ])
    }

    @Test(arguments: [
        "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n", "HTTP/1.1 407 Proxy Authentication Required\r\n\r\n",
        "HTTP/1.1 100 Continue\r\n\r\n", "SSH-2.0-x\r\n\r\n", "200\r\n\r\n", "", "HTTP/1.1 200 OK\r\n\r\nearly",
    ])
    func anyAnswerButATunnelIsARefusal(answer: String) throws {
        let outer = try Outer { $0.send(bytes: Array(answer.utf8)) }
        let refused = Refusals()
        let (proxy, port) = try inner(outer, refused: refused)
        defer { proxy.stop() }
        let client = try TestSocket.connect(port: port)
        client.send("CONNECT api.example.com:443 HTTP/1.1\r\n\r\n")
        let said = client.readToEnd()
        #expect(said.hasPrefix("HTTP/1.1 403 Forbidden\r\n"))
        #expect(said.contains(#""reason":"dial-failed""#))
        #expect(refused.all.withLock { $0 } == [.outerProxyRefused])
    }

    /// Plain HTTP is given to the outer proxy as it stands. The box's proxy
    /// credential stays here, and its `Host` is not what the outer one sees.
    @Test func aPlainRequestNamesItsTargetAsRvAdmittedIt() throws {
        let outer = try Outer { $0.send(bytes: Array("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok".utf8)) }
        let (proxy, port) = try inner(outer, login: "me:secret@")
        defer { proxy.stop() }
        let client = try TestSocket.connect(port: port)
        client.send(
            "GET http://api.example.com/x HTTP/1.1\r\nHost: 169.254.169.254\r\n folded\r\nAccept: */*\r\n"
                + "Proxy-Authorization: Bearer of-the-box\r\n\r\n")
        #expect(client.readToEnd().hasSuffix("ok"))
        #expect(outer.asked == [
            "GET http://api.example.com/x HTTP/1.1\r\nHost: api.example.com:80\r\n"
                + "Proxy-Authorization: Basic bWU6c2VjcmV0\r\nAccept: */*\r\nConnection: close\r\n\r\n",
        ])
    }

    @Test func whatIsNotForTheOuterProxyIsNeverShownToIt() throws {
        let outer = try Outer { $0.send(bytes: Self.opened) }
        let here = try TestUpstream { $0.echo() }
        let refused = Refusals()
        let (proxy, port) = try inner(
            outer, exceptions: "direct.example", policy: EgressHostPolicy(allowedHosts: ["api.example.com", "direct.example"]),
            refused: refused)
        defer { proxy.stop() }
        // Refused by rv's own rules, then dialed by rv and not found.
        for (target, reason) in [
            ("other.example:443", EgressDenialReason.deniedPolicy), ("api.example.com:8443", .deniedPolicy),
            ("direct.example:443", .dnsFailed),
        ] {
            let client = try TestSocket.connect(port: port)
            client.send("CONNECT \(target) HTTP/1.1\r\n\r\n")
            #expect(client.readToEnd().hasPrefix("HTTP/1.1 403"))
            #expect(refused.all.withLock { $0.last } == reason)
        }
        // This machine's own loopback.
        let client = try TestSocket.connect(port: port)
        client.send("CONNECT 127.0.0.1:\(here.port) HTTP/1.1\r\n\r\n")
        let established = Array("HTTP/1.1 200 Connection established\r\n\r\n".utf8)
        #expect(client.read(established.count) == established)
        #expect(outer.asked.isEmpty)
    }

    /// An endpoint with private networks of the owner's is on those networks.
    @Test func anEndpointWithPrivateNetworksIsDialedByRvItself() throws {
        let outer = try Outer { $0.send(bytes: Self.opened) }
        let refused = Refusals()
        let ranges = try EgressAllowedIPs(parsing: ["10.0.5.0/24"])
        let (proxy, port) = try inner(
            outer, policy: EgressHostPolicy(allowedHosts: ["staging.example"], allowedIPs: ["staging.example": ranges]),
            refused: refused)
        defer { proxy.stop() }
        let client = try TestSocket.connect(port: port)
        client.send("CONNECT staging.example:443 HTTP/1.1\r\n\r\n")
        #expect(client.readToEnd().hasPrefix("HTTP/1.1 403"))
        #expect(refused.all.withLock { $0 } == [.dnsFailed])
        #expect(outer.asked.isEmpty)
    }

    #if os(macOS)
    @Test func aMacsProxyVariablesAreNotRead() {
        #expect(EgressOuterProxy.live == nil)
    }
    #endif
}
