import Foundation
import Testing
@testable import RVSecrets
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What one exchange handed on.
private final class HeadSink: SecretResponseSink, @unchecked Sendable {
    private(set) var statuses: [Int] = []
    private(set) var text = ""
    private(set) var ended = ""

    func head(status: Int, headers: [(name: String, value: String)]) { statuses.append(status) }
    func body(_ data: Data) -> Bool {
        text += String(decoding: data, as: UTF8.self)
        return true
    }
    func finish() { ended = "finished" }
    func fail(_ reason: String) { ended = "failed: \(reason)" }
}

/// Behind an `https` proxy corelibs-foundation reports the proxy's answer
/// for the tunnel as the upstream's, and then the upstream's own. An API's
/// `401` reached an agent as `200` (seen 2026-12-26 with `rv run`).
@Suite("The gateway's upstream behind a proxy")
struct URLSessionTunnelTests {
    private typealias Event = URLSessionStreamingExchange.Event

    /// Never resumed: only its identity is used.
    private static let session = URLSession(configuration: .ephemeral)

    private func delivered(tunnelled: Bool = true, _ events: [(event: Event, final: Bool)]) -> HeadSink {
        let exchange = URLSessionStreamingExchange(
            task: Self.session.dataTask(with: URL(fileURLWithPath: "/dev/null")),
            budget: URLSessionStreamingBudget(URLSessionStreamingTransport.Limits()), handoff: nil, tunnelled: tunnelled)
        for (event, final) in events { exchange.push(event, final: final) }
        let sink = HeadSink()
        _ = exchange.deliver(to: sink)
        return sink
    }

    @Test(arguments: [200, 401, 500], ["", "why"])
    func theUpstreamsAnswerCountsAndNotTheTunnels(status: Int, body: String) {
        let sink = delivered([
            (.head(status: 407, headers: []), false), (.head(status: 200, headers: []), false),
            (.head(status: status, headers: []), false),
        ] + (body.isEmpty ? [] : [(.body(Data(body.utf8)), false)]) + [(.finish, false)])
        #expect(sink.statuses == [status])
        #expect(sink.text == body)
        #expect(sink.ended == "finished")
    }

    /// The proxy's refusal is not the upstream's `403`.
    @Test func aTunnelTheProxyRefusesIsAFailureAndNoAnswer() {
        let sink = delivered([(.head(status: 403, headers: []), false), (.fail("no tunnel"), false)])
        #expect(sink.statuses.isEmpty)
        #expect(sink.ended == "failed: no tunnel")
    }

    /// A cancelled challenge ends the task with an error; its head is the upstream's.
    @Test func aChallengesHeadIsHandedOnAtOnce() {
        let sink = delivered([
            (.head(status: 200, headers: []), false), (.head(status: 401, headers: []), true), (.fail("cancelled"), false),
        ])
        #expect(sink.statuses == [401])
    }

    @Test func withoutAProxyTheFirstHeadIsHandedOnAtOnce() {
        let sink = delivered(tunnelled: false, [(.head(status: 200, headers: []), false), (.fail("cut"), false)])
        #expect(sink.statuses == [200])
        #expect(sink.ended == "failed: cut")
    }

    @Test(arguments: ["https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY"])
    func onLinuxAProxyInTheEnvironmentMeansATunnel(name: String) {
        #if canImport(Darwin)
        let expected = false
        #else
        let expected = true
        #endif
        #expect(URLSessionStreamingTransport.tunnels([name: "http://127.0.0.1:3128"]) == expected)
        #expect(URLSessionStreamingTransport.tunnels([name: ""]) == false)
        #expect(URLSessionStreamingTransport.tunnels(["HTTP_PROXY": "http://127.0.0.1:3128"]) == false)
    }
}
