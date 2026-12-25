import Foundation
import RVDomain
import Testing
@testable import RVEgress
@testable import RVIsolation
@testable import RVSecrets
import RVIPC
import RVIsolationCore

/// Plan pieces 4.1-4.3 at the gateway: a box's key to GitHub goes through
/// the one rule table, an ask binds the push's ref tuple (not its pack
/// bytes), and git gets its answer in git's own protocol.
@Suite("Secret gateway edge rules")
struct SecretGatewayEdgeTests {
    static func json(upstream: String, allow: String = "") -> String {
        """
        {"version":1,"secrets":[
          {"name":"GH","source":{"hostEnvironment":{"variable":"FAKE_GH"}},
           "delivery":{"gateway":{"upstream":"\(upstream)","baseURLEnv":"GH_API"\(allow)}}}
        ]}
        """
    }

    static let a = String(repeating: "a", count: 40)
    static let b = String(repeating: "b", count: 40)
    static let zero = String(repeating: "0", count: 40)

    struct Harness {
        let fixture: SecretsFixture
        let broker: SecretLaunchBroker
        let upstream: RecordingUpstream
        let lease: SecretLease
        let park: ParkHarness
        let port: Int
        let project: URL
        var placeholder: String { lease.environment.first { $0.name == "GH" }?.value ?? "" }

        func tearDown() {
            broker.stop()
            fixture.tearDown()
            park.cleanup()
            try? FileManager.default.removeItem(at: project)
        }
    }

    private func harness(upstream: String = "https://github.com", guarded: Bool = true, allow: String = "") throws -> Harness {
        let fixture = try SecretsFixture(Self.json(upstream: upstream, allow: allow))
        let recording = RecordingUpstream()
        let resolver = SecretResolver { _ in .success(SecretValue("ghp_realtoken_edge")!) }
        let broker = SecretLaunchBroker(
            configDirectory: fixture.directory, resolver: resolver, transport: recording.transport,
            peers: .fixed(.member), workspace: "W1",
            approvalTiming: GatewayApprovalTiming(wait: 0.2, poll: 0.01, maximumWaiting: 4))
        let lease = try broker.lease(names: ["GH"], agent: nil).get()
        broker.bind(lease, processGroup: testProcessGroup)
        let park = try ParkHarness()
        broker.bind(lease, approver: try #require(park.session.secretRequestApprover()))
        let project = FileManager.default.temporaryDirectory.appendingPathComponent("edge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try "[core]\n\tbare = false\n[remote \"origin\"]\n\turl = https://github.com/chris/rv.git\n"
            .write(to: project.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)
        if guarded { broker.guardEdge(lease, projectRoot: project.path) }
        return Harness(
            fixture: fixture, broker: broker, upstream: recording, lease: lease, park: park,
            port: try #require(broker.gatewayPort), project: project)
    }

    static func pkt(_ text: String) -> String {
        String(format: "%04x", text.utf8.count + 4) + text
    }

    static func pushBody(_ command: String, pack: String = "PACKxyz") -> String {
        pkt(command + "\0 report-status side-band-64k agent=git/2.43.0\n") + "0000" + pack
    }

    private func push(_ h: Harness, _ command: String, pack: String = "PACKxyz") throws -> GatewayExchange {
        let body = Self.pushBody(command, pack: pack)
        return try gatewayExchange(port: h.port,
            "POST /s/GH/chris/rv.git/git-receive-pack HTTP/1.1\r\nAuthorization: Basic \(h.placeholder)\r\n"
                + "Content-Type: application/x-git-receive-pack-request\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
    }

    private func edgeAsks(_ h: Harness) -> [SecretRequestAction] {
        h.park.backend.snapshot.creates.compactMap {
            if case .secretRequest(let request) = $0.action { return request }
            return nil
        }
    }

    private func refusals(_ fixture: SecretsFixture) -> [String] {
        fixture.auditLines.filter { $0["kind"] as? String == "secret.use" }
            .compactMap { ($0["detail"] as? [String: String])?["refusal"] }
    }

    @Test func aFeatureBranchPushPasses() throws {
        let h = try harness()
        defer { h.tearDown() }
        #expect(try push(h, "\(Self.a) \(Self.b) refs/heads/feature").status == 200)
        #expect(h.upstream.requests.count == 1)
        #expect(edgeAsks(h).isEmpty)
    }

    @Test func aPushToMainWaitsInGitsOwnWordsThenTheSameTupleGoesThroughOnce() throws {
        let h = try harness()
        defer { h.tearDown() }
        let held = try push(h, "\(Self.a) \(Self.b) refs/heads/main")
        #expect(held.status == 200)
        #expect(held.headers["content-type"] == "application/x-git-receive-pack-result")
        #expect(held.body.contains("rv: waiting for your OK: push to main in chris/rv"))
        #expect(held.body.contains("ng refs/heads/main waiting for your OK in rv"))
        #expect(h.upstream.requests.isEmpty)
        let asked = try #require(edgeAsks(h).first)
        #expect(asked.operationHeaders.first?.name == "x-rv-edge")
        #expect(asked.operationHeaders.first?.value.contains("aaaaaaaaaaaa..bbbbbbbbbbbb") == true)

        let approval = try #require(h.park.backend.snapshot.created.first)
        h.park.backend.setStatusScript([.authorized], for: approval.approvalID)
        h.park.backend.setConsumable(approval.approvalID)
        // git rebuilds the pack on retry: different bytes, same tuple.
        #expect(try push(h, "\(Self.a) \(Self.b) refs/heads/main", pack: "PACKdifferent").status == 200)
        #expect(h.upstream.requests.count == 1)
        #expect(h.upstream.requests.first?.headers["authorization"] == "Basic ghp_realtoken_edge")
        #expect(h.park.backend.snapshot.consumeCalls == [approval.approvalID])

        // Single use: the next push to main asks again.
        let again = try push(h, "\(Self.a) \(Self.b) refs/heads/main")
        #expect(again.body.contains("waiting for your OK"))
        #expect(h.upstream.requests.count == 1)
        #expect(refusals(h.fixture) == ["approvalPending", "approvalPending"])
    }

    /// The lease ends between the human's yes and the push leaving.
    @Test func aPushApprovedAfterItsSecretWasRevokedDoesNotLeave() throws {
        let h = try harness()
        defer { h.tearDown() }
        _ = try push(h, "\(Self.a) \(Self.b) refs/heads/main")
        let approval = try #require(h.park.backend.snapshot.created.first)
        h.park.backend.setStatusDefault(.authorized)
        h.park.backend.setConsumable(approval.approvalID)
        h.park.backend.setOnConsume { [broker = h.broker, lease = h.lease] _ in broker.revoke(lease) }
        #expect(try push(h, "\(Self.a) \(Self.b) refs/heads/main").status == 403)
        #expect(h.park.backend.snapshot.consumeCalls == [approval.approvalID])
        #expect(h.upstream.requests.isEmpty)
        #expect(refusals(h.fixture).last == "unknownPlaceholder")
    }

    @Test func aDifferentNewCommitIsADifferentAsk() throws {
        let h = try harness()
        defer { h.tearDown() }
        _ = try push(h, "\(Self.a) \(Self.b) refs/heads/main")
        let approval = try #require(h.park.backend.snapshot.created.first)
        h.park.backend.setStatusDefault(.authorized)
        h.park.backend.setConsumable(approval.approvalID)
        let other = String(repeating: "c", count: 40)
        // A new approval is filed for it; the first one cannot be spent on it.
        let refused = try push(h, "\(Self.a) \(other) refs/heads/main")
        #expect(refused.body.contains("ng refs/heads/main ") && (refused.body.contains(" by rv") || refused.body.contains(" in rv")))
        #expect(h.park.backend.snapshot.consumeCalls.allSatisfy { $0 != approval.approvalID })
        #expect(h.upstream.requests.isEmpty)
        #expect(edgeAsks(h).count == 2)
    }

    @Test func deletingMainStopsWithoutAnAsk() throws {
        let h = try harness()
        defer { h.tearDown() }
        let stopped = try push(h, "\(Self.a) \(Self.zero) refs/heads/main", pack: "")
        #expect(stopped.status == 200)
        #expect(stopped.body.contains("rv: stopped: the push deletes main in chris/rv"))
        #expect(stopped.body.contains("ng refs/heads/main stopped by rv"))
        #expect(edgeAsks(h).isEmpty)
        #expect(h.upstream.requests.isEmpty)
        #expect(refusals(h.fixture) == ["edgeStopped"])
    }

    @Test func anAPIMergeIsHeldAsAPlainPendingRefusal() throws {
        let h = try harness(upstream: "https://api.github.com")
        defer { h.tearDown() }
        let body = "{\"merge_method\":\"squash\"}"
        let exchange = try gatewayExchange(port: h.port,
            "PUT /s/GH/repos/chris/rv/pulls/7/merge HTTP/1.1\r\nAuthorization: Bearer \(h.placeholder)\r\n"
                + "Content-Length: \(body.utf8.count)\r\n\r\n\(body)")
        #expect(exchange.status == 403)
        #expect(h.upstream.requests.isEmpty)
        #expect(edgeAsks(h).first?.operationHeaders.first?.value.contains("merge of pull request #7") == true)
    }

    /// The push preset in the box: the edge reads every push.
    @Test func thePushPresetPushesThroughTheEdgeRules() throws {
        let h = try harness(allow: #","allow":["github-push"]"#)
        defer { h.tearDown() }
        #expect(try push(h, "\(Self.a) \(Self.b) refs/heads/feature").status == 200)
        #expect(h.upstream.requests.count == 1)
        let held = try push(h, "\(Self.a) \(Self.b) refs/heads/main")
        #expect(held.body.contains("ng refs/heads/main waiting for your OK in rv"))
        #expect(h.upstream.requests.count == 1)
        // A non-release tag passes and is logged; a release tag asks.
        #expect(try push(h, "\(Self.zero) \(Self.b) refs/tags/nightly").body.contains("ng ") == false)
        #expect(h.upstream.requests.count == 2)
        #expect(try push(h, "\(Self.zero) \(Self.b) refs/tags/v1.0.0").body.contains("ng refs/tags/v1.0.0"))
        #expect(h.upstream.requests.count == 2)
    }

    /// Outside a box no edge rules read the push, so a push rule is not spent.
    @Test func withoutTheEdgeThePushPresetRefusesThePush() throws {
        let h = try harness(guarded: false, allow: #","allow":["github-push"]"#)
        defer { h.tearDown() }
        #expect(try push(h, "\(Self.a) \(Self.b) refs/heads/feature").status == 403)
        #expect(h.upstream.requests.isEmpty)
        #expect(refusals(h.fixture).contains("outsideAllowRules"))
        // Fetch still works.
        let fetched = try gatewayExchange(port: h.port,
            "GET /s/GH/chris/rv.git/info/refs?service=git-upload-pack HTTP/1.1\r\nAuthorization: Basic \(h.placeholder)\r\n\r\n")
        #expect(fetched.status == 200)
    }

    @Test func withoutTheEdgeThePushIsUnread() throws {
        let h = try harness(guarded: false)
        defer { h.tearDown() }
        #expect(try push(h, "\(Self.a) \(Self.zero) refs/heads/main", pack: "").status == 200)
        #expect(h.upstream.requests.count == 1)
    }

    @Test func scopeReadsTheOriginRemoteAndDefaultBranch() {
        let scope = GitHubEdgeScope.parse(
            config: "[remote \"upstream\"]\n\turl = https://github.com/other/x\n[remote \"origin\"]\n\turl = git@github.com:Chris/rv.git\n",
            originHead: "ref: refs/remotes/origin/trunk\n")
        #expect(scope.repository?.description == "chris/rv")
        #expect(scope.protectedBranches == ["main", "master", "trunk"])
        // Spellings git reads the same way.
        for url in [
            "url = https://github.com/chris/rv\r", "url = \"https://github.com/chris/rv\"\r",
            "url = git@github.com:chris/rv.git  ; mine", "URL=\"https://github.com/chris/rv\" # mine",
        ] {
            let config = "[core]\r\n\tbare = false\r\n[Remote  \"origin\"]\r\n\t\(url)\n[branch \"main\"]\r\n"
            #expect(GitHubEdgeScope.parse(config: config, originHead: nil).repository?.description == "chris/rv", "\(url)")
        }
        for config in [
            "", "[remote \"origin\"]\n\turl = \"https://github.com/chris/rv\n", "[remote \"Origin\"]\n\turl = https://github.com/chris/rv\n",
            "[remote \"origin\"]\n\tpushurl = https://github.com/chris/rv\n",
        ] {
            #expect(GitHubEdgeScope.parse(config: config, originHead: nil).repository == nil, "\(config)")
        }
    }

    @Test func tablesFollowTheUpstream() throws {
        let scope = GitHubEdgeScope(repository: nil)
        #expect(GatewayEdgeTable.forUpstream(URL(string: "https://api.github.com")!, signing: nil, scope: scope) == .github(scope))
        #expect(GatewayEdgeTable.forUpstream(URL(string: "https://registry.npmjs.org")!, signing: nil, scope: scope) == .publish)
        #expect(GatewayEdgeTable.forUpstream(URL(string: "https://api.example.com")!, signing: nil, scope: scope) == nil)
    }

    // MARK: 4.6

    @Test func aLANLiteralOrSSHPortGetsOneLine() {
        let lan = EgressDenialResponse(reason: .addressFiltered, host: "192.168.1.20", port: 443)
        #expect(String(decoding: lan.body, as: UTF8.self).contains(#""no_route":"rv: the box has no route to your local network"#))
        let ssh = EgressDenialResponse(reason: .deniedPolicy, host: "github.com", port: 22)
        #expect(String(decoding: ssh.body, as: UTF8.self).contains("no raw ssh"))
    }

    @Test func aNameThatResolvesPrivatelyGetsNoLine() {
        // The resolver's answer stays off the wire: same bytes as any dial failure.
        let named = EgressDenialResponse(reason: .addressFiltered, host: "intranet.example", port: 443)
        let failed = EgressDenialResponse(reason: .dialFailed, host: "intranet.example", port: 443)
        #expect(named.noRoute == nil)
        #expect(named.bytes == failed.bytes)
    }
}
