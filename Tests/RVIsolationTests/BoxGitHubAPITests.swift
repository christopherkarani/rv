import Foundation
import RVDomain
import Testing
@testable import RVIsolation
@testable import RVSecrets

/// gh in the box (decided 2026-12-09): gh's key is the GitHub login as a
/// stand-in, sent through rv's gateway to api.github.com, where the GitHub
/// edge rules decide. Reads pass, the project's own feature work passes,
/// writes to another repo and merges ask, and with no edge rules on the
/// key nothing but a read goes through.
@Suite("gh in the box: gateway key and box home")
struct BoxGitHubAPITests {
    static let login = SecretDefinition(
        name: "GITHUB_TOKEN", source: .keychain(service: "rv.secrets", account: "GITHUB_TOKEN"),
        delivery: .gateway(SecretGatewayBinding(upstream: URL(string: "https://api.github.com")!, baseURLEnv: "GITHUB_API_URL")))
    static let realToken = "ghp_realtoken_for_gh_in_the_box"

    struct Harness {
        let fixture: SecretsFixture
        let broker: SecretLaunchBroker
        let upstream: RecordingUpstream
        let lease: SecretLease
        let park: ParkHarness
        let port: Int
        let project: URL
        var placeholder: String { lease.environment.first { $0.name == BoxGitHubAPI.secretName }?.value ?? "" }

        func tearDown() {
            broker.stop()
            fixture.tearDown()
            park.cleanup()
            try? FileManager.default.removeItem(at: project)
        }

        func call(_ method: String, _ path: String, body: String = "") throws -> GatewayExchange {
            try gatewayExchange(port: port,
                "\(method) /s/\(BoxGitHubAPI.secretName)\(path) HTTP/1.1\r\nHost: api.github.com\r\n"
                    + "Authorization: token \(placeholder)\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
        }

        var asks: [SecretRequestAction] {
            park.backend.snapshot.creates.compactMap {
                if case .secretRequest(let request) = $0.action { return request }
                return nil
            }
        }
    }

    private func harness(guarded: Bool = true) throws -> Harness {
        let definition = try #require(BoxGitHubAPI.definition(sharing: Self.login))
        let json = String(decoding: SecretsConfiguration(secrets: [definition]).encoded(), as: UTF8.self)
        let fixture = try SecretsFixture(json)
        let recording = RecordingUpstream()
        let resolver = SecretResolver { _ in .success(SecretValue(Self.realToken)!) }
        let broker = SecretLaunchBroker(
            configDirectory: fixture.directory, resolver: resolver, transport: recording.transport,
            peers: .fixed(.member), workspace: "W1",
            approvalTiming: GatewayApprovalTiming(wait: 0.2, poll: 0.01, maximumWaiting: 4))
        let lease = try broker.lease(names: [BoxGitHubAPI.secretName], agent: "claude").get()
        broker.bind(lease, processGroup: testProcessGroup)
        let park = try ParkHarness()
        broker.bind(lease, approver: try #require(park.session.secretRequestApprover()))
        let project = FileManager.default.temporaryDirectory.appendingPathComponent("gh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try "[remote \"origin\"]\n\turl = git@github.com:chris/rv.git\n"
            .write(to: project.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)
        if guarded { broker.guardEdge(lease, projectRoot: project.path) }
        return Harness(
            fixture: fixture, broker: broker, upstream: recording, lease: lease, park: park,
            port: try #require(broker.gatewayPort), project: project)
    }

    @Test func theKeySharesTheLoginsItemAndReachesOnlyTheAPI() throws {
        let definition = try #require(BoxGitHubAPI.definition(sharing: Self.login))
        #expect(definition.name == "RV_GH_GITHUB")
        #expect(definition.source == Self.login.source)
        guard case .gateway(let binding) = definition.delivery else {
            Issue.record("expected gateway delivery")
            return
        }
        #expect(binding.upstream.absoluteString == "https://api.github.com")
        #expect(binding.surfaces == [.header])
        // It survives secrets.json as written.
        let reread = try SecretsConfiguration.decode(SecretsConfiguration(secrets: [definition]).encoded()).get()
        #expect(reread.secret(named: "RV_GH_GITHUB") == definition)
        // Only a login in rv's key store is shared.
        var pasted = Self.login
        pasted.source = .hostEnvironment(variable: "GITHUB_TOKEN")
        #expect(BoxGitHubAPI.definition(sharing: pasted) == nil)
    }

    @Test func readsAnywhereAndTheProjectsOwnFeatureWorkPass() throws {
        let h = try harness()
        defer { h.tearDown() }
        #expect(try h.call("GET", "/repos/someone/else/issues?state=open").status == 200)
        #expect(try h.call("POST", "/repos/chris/rv/pulls", body: #"{"head":"feature","base":"main"}"#).status == 200)
        let query = #"{"query":"query { viewer { login } }"}"#
        #expect(try h.call("POST", "/graphql", body: query).status == 200)
        #expect(h.upstream.requests.count == 3)
        #expect(h.upstream.requests.first?.url == "https://api.github.com/repos/someone/else/issues?state=open")
        #expect(h.upstream.requests.allSatisfy { $0.headers["authorization"] == "token \(Self.realToken)" })
        #expect(h.asks.isEmpty)
    }

    @Test func aWriteToAnotherRepoAsksAndNothingLeaves() throws {
        let h = try harness()
        defer { h.tearDown() }
        let comment = try h.call("POST", "/repos/someone/else/issues/1/comments", body: #"{"body":"hi"}"#)
        #expect(comment.status == 403)
        #expect(h.upstream.requests.isEmpty)
        #expect(h.asks.first?.operationHeaders.first?.value.contains("someone/else, which is not this project's remote") == true)
    }

    @Test func aMergeOrMainChangeThroughTheAPIAsks() throws {
        let h = try harness()
        defer { h.tearDown() }
        #expect(try h.call("PUT", "/repos/chris/rv/pulls/7/merge", body: #"{"merge_method":"squash"}"#).status == 403)
        let merge = #"{"query":"mutation($i: MergePullRequestInput!) { mergePullRequest(input: $i) { clientMutationId } }","variables":{"i":{"pullRequestId":"PR_1"}}}"#
        #expect(try h.call("POST", "/graphql", body: merge).status == 403)
        #expect(h.upstream.requests.isEmpty)
        #expect(h.asks.count == 2)
    }

    @Test func deletingTheRepoStops() throws {
        let h = try harness()
        defer { h.tearDown() }
        #expect(try h.call("DELETE", "/repos/chris/rv").status == 403)
        #expect(h.upstream.requests.isEmpty)
        #expect(h.asks.isEmpty)
    }

    /// Fail closed: a lease of gh's key that no box rule table reads.
    @Test func withoutTheEdgeRulesOnlyReadsGoThrough() throws {
        let h = try harness(guarded: false)
        defer { h.tearDown() }
        #expect(try h.call("GET", "/user").status == 200)
        #expect(try h.call("POST", "/repos/chris/rv/pulls", body: "{}").status == 403)
        #expect(try h.call("POST", "/graphql", body: #"{"query":"query { viewer { login } }"}"#).status == 403)
        #expect(h.upstream.requests.count == 1)
    }

    // MARK: Box home

    static let placeholder = "rvph_" + String(repeating: "c", count: 32)
    static let token = String(repeating: "1e", count: 16)

    @Test func theVMHomeGetsGhsConfigWithTheStandInOnly() throws {
        let fixture = try BoxHomeFixture()
        defer { fixture.tearDown() }
        try fixture.put(".config/gh/hosts.yml", "github.com:\n    oauth_token: \(Self.realToken)\n")
        let stageRoot = fixture.root.appendingPathComponent("stage").path
        let lease = [
            (BoxGitHubAPI.secretName, Self.placeholder),
            (BoxGitHubAPI.baseURLEnv, "http://127.0.0.1:41002/s/RV_GH_GITHUB"),
        ]
        let plan = try #require(BoxAgentLaunchStaging.stageGuestHome(
            agent: .claude, lease: lease, stageRoot: stageRoot, token: Self.token, workspace: fixture.root.path,
            projectPathInBox: nil, hostHome: fixture.host))
        let config = try #require(plan.home.file(".config/gh/config.yml"))
        let hosts = try #require(plan.home.file(".config/gh/hosts.yml"))
        #expect(config.rvOwned && hosts.rvOwned)
        let configText = String(decoding: config.contents, as: UTF8.self)
        #expect(configText.contains("\nhttp_unix_socket: /run/rv/gh.sock\n"))
        #expect(configText.contains("\nversion: \"1\"\n"))
        let hostsText = String(decoding: hosts.contents, as: UTF8.self)
        #expect(hostsText.contains("github.com:\n    oauth_token: \(Self.placeholder)\n"))
        let folder = "\(stageRoot)/\(Self.token)"
        #expect(FileManager.default.contents(atPath: "\(folder)/owned/.config/gh/hosts.yml") == hosts.contents)
        // The Mac's own gh login never travels.
        let walker = FileManager.default.enumerator(atPath: stageRoot)
        while let relative = walker?.nextObject() as? String {
            guard let data = FileManager.default.contents(atPath: "\(stageRoot)/\(relative)") else { continue }
            #expect(SecretPatternRules.contains(Array(Self.realToken.utf8), in: Array(data)) == false, "\(relative)")
        }
    }

    @Test func theCageAndALeaseWithoutTheKeyGetNoGhConfig() throws {
        let fixture = try BoxHomeFixture()
        defer { fixture.tearDown() }
        let lease = [(BoxGitHubAPI.secretName, Self.placeholder)]
        // The cage relays no gh socket.
        let cage = try #require(BoxAgentLaunchStaging.stage(
            agent: .claude, lease: lease, boxHome: fixture.box, workspace: fixture.root.path, projectPathInBox: nil,
            hostHome: fixture.host))
        #expect(cage.home.file(".config/gh/hosts.yml") == nil)
        let vm = try #require(BoxAgentLaunchStaging.stageGuestHome(
            agent: .codex, lease: [], stageRoot: fixture.root.appendingPathComponent("stage").path, token: Self.token,
            workspace: fixture.root.path, projectPathInBox: nil, hostHome: fixture.host))
        #expect(vm.home.file(".config/gh/config.yml") == nil)
    }

    @Test func aBoxLeasesTheKeyWheneverRVHoldsIt() throws {
        let definition = try #require(BoxGitHubAPI.definition(sharing: Self.login))
        let configuration = SecretsConfiguration(secrets: [Self.login, definition])
        #expect(BoxAgentLaunchPlan.leaseNames(login: nil, remote: nil, configuration: configuration) == ["RV_GH_GITHUB"])
        #expect(BoxAgentLaunchPlan.leaseNames(login: nil, remote: nil, configuration: SecretsConfiguration()).isEmpty)
    }
}
