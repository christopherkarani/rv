import Foundation
import RVPolicy
import Synchronization
import Testing
@testable import RVIsolation
@testable import RVSecrets

/// A key the cloud platform adds to requests: rv holds only a stand-in.
@Suite("Secrets the platform holds")
struct SecretPlatformSourceTests {
    private static let upstream = URL(string: "https://api.example.com/v1")!
    /// The platform's own stand-in, as one of them words it.
    private static let theirs = "sbx-cs-9f8e7d6c5b4a"

    private static func definition(_ name: String = "OPENAI_API_KEY", variable: String? = nil) -> SecretDefinition {
        SecretDefinition(
            name: name, source: .platform(variable: variable),
            delivery: .gateway(SecretGatewayBinding(upstream: upstream, baseURLEnv: "\(name)_URL", placeholderPrefix: "sk-")))
    }

    private static func fixture(_ definitions: [SecretDefinition]) throws -> SecretsFixture {
        try SecretsFixture(String(decoding: SecretsConfiguration(secrets: definitions).encoded(), as: UTF8.self))
    }

    private static func resolver(_ environment: [String: String] = [:]) -> SecretResolver {
        .live(environment: environment, home: "/nonexistent-home")
    }

    private func reason(_ source: String, delivery: String) -> String? {
        let text = #"{"version":1,"secrets":[{"name":"A","source":\#(source),"delivery":\#(delivery)}]}"#
        if case .failure(.invalid(let reason)) = SecretsConfiguration.decode(Data(text.utf8)) { return reason }
        return nil
    }

    // MARK: secrets.json

    @Test func bothFormsRoundTrip() throws {
        for (variable, json) in [(nil, "{}"), ("OPENAI_API_KEY", #"{"variable":"OPENAI_API_KEY"}"#)] as [(String?, String)] {
            let text = #"{"version":1,"secrets":[{"name":"A","source":{"platform":\#(json)},"#
                + #""delivery":{"gateway":{"upstream":"https://api.example.com","baseURLEnv":"A_URL"}}}]}"#
            let configuration = try SecretsConfiguration.decode(Data(text.utf8)).get()
            #expect(configuration.secrets.first?.source == .platform(variable: variable))
            #expect(try SecretsConfiguration.decode(configuration.encoded()).get() == configuration)
        }
    }

    @Test func onlyAGatewayCanCarryIt() {
        let gateway = #"{"gateway":{"upstream":"https://api.example.com","baseURLEnv":"A_URL"}}"#
        #expect(reason(#"{"platform":{}}"#, delivery: gateway) == nil)
        #expect(reason(#"{"platform":{}}"#, delivery: #"{"environment":{}}"#)
            == "A.source.platform needs gateway delivery; rv has no value to put in the environment")
        #expect(reason(#"{"platform":{}}"#, delivery: """
            {"awsSigV4":{"upstream":"https://s3.us-east-1.amazonaws.com","region":"us-east-1","service":"s3","endpointEnv":"E"}}
            """) == "A.source.platform needs gateway delivery; rv has no value to put in the environment")
        #expect(reason(#"{"platform":{"variable":"not a name"}}"#, delivery: gateway)
            == "A.source.platform.variable must be an environment variable name")
        #expect(reason(#"{"platform":{"variable":7}}"#, delivery: gateway)
            == "A.source.platform.variable must be an environment variable name")
        #expect(reason(#"{"platform":{"value":"x"}}"#, delivery: gateway) == "unknown key \"value\" in A.source.platform")
    }

    // MARK: release

    @Test func aCageGetsItAndNothingThatHoldsAValueDoes() throws {
        let release = SecretRelease(resolver: Self.resolver(), policy: nil)
        let released = try #require(try release.release([Self.definition()], to: .cage).get().first)
        #expect(released.text == SecretPlatformKey.standIn)
        for target in [SecretTarget.stdioServer, .header] {
            guard case .failure(.refused("OPENAI_API_KEY", .gatewayOnly)) = release.release([Self.definition()], to: target) else {
                Issue.record("a stand-in was released to \(target) as if it were the key")
                continue
            }
        }
    }

    @Test func theVariableMustBeSet() throws {
        let definition = Self.definition(variable: "PLATFORM_KEY")
        let set = SecretRelease(resolver: Self.resolver(["PLATFORM_KEY": Self.theirs]), policy: nil)
        #expect(try set.release([definition], to: .cage).get().first?.text == Self.theirs)
        let unset = SecretRelease(resolver: Self.resolver(["OTHER": Self.theirs]), policy: nil)
        guard case .failure(.refused(_, .resolution(.notFound(let detail)))) = unset.release([definition], to: .cage) else {
            Issue.record("rv's own stand-in must not take the place of the platform's")
            return
        }
        #expect(detail == "host variable PLATFORM_KEY is not set; it holds your platform's stand-in")
    }

    /// A policy that lists its sources does not let this one in by itself.
    @Test func anOrganizationMustAllowIt() throws {
        let policy = try ManagedPolicy.decode(Data(
            #"{"version":1,"secrets":{"allowedSources":["keychain","hostEnvironment"]}}"#.utf8)).get()
        let refused = SecretRelease(resolver: Self.resolver(), policy: policy).release([Self.definition()], to: .cage)
        guard case .failure(.refused(_, .organizationPolicy(.source(kind: .platform)))) = refused else {
            Issue.record("a source the policy does not list was released")
            return
        }
    }

    /// Its stand-in in a file gives nothing away, and rv reads nothing to look for.
    @Test func aLeakScanHasNothingToLookFor() throws {
        let reads = Mutex(0)
        let resolver = SecretResolver { _ in
            reads.withLock { $0 += 1 }
            return .success(SecretValue(Self.theirs)!)
        }
        let release = SecretRelease(resolver: resolver, policy: nil)
        #expect(try release.scanValues(Self.definition()).get() == HostScan(values: [], unreadable: []))
        #expect(try release.scanValues(Self.definition(variable: "PLATFORM_KEY")).get()
            == HostScan(values: [], unreadable: []))
        #expect(reads.withLock { $0 } == 0)
    }

    // MARK: launches

    /// The process gets a placeholder; the request leaves with the stand-in
    /// the platform writes over or swaps; the records say who has the key.
    @Test(arguments: [nil, "PLATFORM_KEY"] as [String?])
    func aRequestLeavesWithTheStandIn(variable: String?) throws {
        let fixture = try Self.fixture([Self.definition(variable: variable)])
        defer { fixture.tearDown() }
        let upstream = RecordingUpstream(echoesAuthorization: true)
        let broker = SecretLaunchBroker(
            configDirectory: fixture.directory, resolver: Self.resolver(["PLATFORM_KEY": Self.theirs]),
            transport: upstream.transport, peers: .fixed(.member), workspace: nil)
        defer { broker.stop() }
        let lease = try broker.lease(names: ["OPENAI_API_KEY"], agent: nil, placeholdersOnly: true).get()
        broker.bind(lease, runtime: "R1")
        broker.bind(lease, processGroup: testProcessGroup)
        let placeholder = try #require(lease.placeholders.first).text
        #expect(lease.environment.first?.value == placeholder)
        #expect(placeholder.hasPrefix("sk-rvph_"))

        let answer = try gatewayExchange(port: try #require(broker.gatewayPort),
            "GET /s/OPENAI_API_KEY/models HTTP/1.1\r\nAuthorization: Bearer \(placeholder)\r\n\r\n")
        #expect(answer.status == 200)
        let sent = variable == nil ? SecretPlatformKey.standIn : Self.theirs
        let seen = try #require(upstream.requests.first)
        #expect(seen.url == "https://api.example.com/v1/models")
        #expect(seen.headers["authorization"] == "Bearer \(sent)")
        // An answer that quotes the stand-in gives back the placeholder, as for any key.
        #expect(answer.body.contains(sent) == false)
        #expect(answer.body.contains(placeholder))

        let details = fixture.auditLines.filter { $0["kind"] as? String == "secret.use" }
        #expect(details.count == 3, "staged, forwarded and answered")
        #expect(details.first?["reason"] as? String == "staged for launch; your platform adds the key")
        #expect((details.first?["detail"] as? [String: String])?["provider"] == "platform")
        #expect(details.allSatisfy { ($0["detail"] as? [String: String])?["fingerprint"] == nil })
        #expect(fixture.auditText.contains(sent) == false)
    }

    /// The usual advice, to store a new value, would send its reader nowhere.
    @Test func aRefusedRequestPointsAtThePlatform() throws {
        let fixture = try Self.fixture([Self.definition()])
        defer { fixture.tearDown() }
        let broker = SecretLaunchBroker(
            configDirectory: fixture.directory, resolver: Self.resolver(),
            transport: RecordingUpstream(status: 401).transport, peers: .fixed(.member), workspace: nil)
        defer { broker.stop() }
        let lease = try broker.lease(names: ["OPENAI_API_KEY"], agent: nil).get()
        broker.bind(lease, processGroup: testProcessGroup)
        let placeholder = try #require(lease.placeholders.first).text
        let answer = try gatewayExchange(port: try #require(broker.gatewayPort),
            "GET /s/OPENAI_API_KEY/models HTTP/1.1\r\nAuthorization: Bearer \(placeholder)\r\n\r\n")
        #expect(answer.status == 502)
        #expect(answer.body.contains(
            "the upstream refused the key your platform adds for OPENAI_API_KEY, or your platform added none; "
                + "set it up there for this host"))
        #expect(answer.body.contains("rv secrets add") == false)
    }

    /// rv's own word is no secret, and other variables may well hold it; a
    /// platform's stand-in spends its key from this machine, so a copy goes.
    @Test func onlyThePlatformsOwnStandInCountsAsAValue() throws {
        let fixture = try Self.fixture([Self.definition(), Self.definition("OTHER_KEY", variable: "PLATFORM_KEY")])
        defer { fixture.tearDown() }
        let broker = SecretLaunchBroker(
            configDirectory: fixture.directory, resolver: Self.resolver(["PLATFORM_KEY": Self.theirs]),
            transport: RecordingUpstream().transport, workspace: nil)
        defer { broker.stop() }
        let theirs = try #require(SecretValue(Self.theirs))
        #expect(try broker.lease(names: ["OPENAI_API_KEY"], agent: nil).get().realValues == [])
        #expect(try broker.lease(names: ["OTHER_KEY"], agent: nil).get().realValues == [theirs])
    }

    @Test func aCommandDoesNotInheritTheVariableTheStandInIsReadFrom() {
        let parent = ["PATH": "/usr/bin:/bin", "PLATFORM_KEY": Self.theirs, "COPY": Self.theirs, "OPENAI_API_KEY": "x"]
        let built = SecretRunEnvironment.build(
            parent: parent, selected: [Self.definition(variable: "PLATFORM_KEY")], skipped: [],
            lease: [("OPENAI_API_KEY", "sk-rvph_0123")], realValues: [SecretValue(Self.theirs)!])
        #expect(built == ["PATH": "/usr/bin:/bin", "OPENAI_API_KEY": "sk-rvph_0123"])
        let skipped = SecretRunEnvironment.build(
            parent: parent, selected: [], skipped: [Self.definition(variable: "PLATFORM_KEY")], lease: [], realValues: [])
        #expect(skipped == ["PATH": "/usr/bin:/bin", "COPY": Self.theirs])
    }

    /// Unlike a `hostEnvironment` source, whose variable holds the key itself.
    @Test func aServerRvStartsMayHaveOne() throws {
        let fixture = try Self.fixture([Self.definition(), Self.definition("OTHER_KEY", variable: "PLATFORM_KEY")])
        defer { fixture.tearDown() }
        let broker = SecretPlaceholderBroker(
            configDirectory: fixture.directory, resolver: Self.resolver(["PLATFORM_KEY": Self.theirs]),
            transport: RecordingUpstream().transport, peers: .alwaysMember)
        defer { broker.stop() }
        let lease = try broker.lease(["OPENAI_API_KEY", "OTHER_KEY"], server: "fixture").get()
        #expect(lease.environment.count == 4)
        #expect(lease.environment.contains { $0.value.contains(Self.theirs) } == false)
        #expect(lease.holdsRealValue(environment: ["PLATFORM_KEY": Self.theirs], arguments: []))
        #expect(lease.holdsRealValue(environment: ["NOTE": SecretPlatformKey.standIn], arguments: []) == false)
    }

    // MARK: words

    @Test func whereThereIsNoStoreTheWayOnIsNamed() {
        let advice = "; if your cloud platform adds this key to requests, leave it there: "
            + "rv secrets add OPENAI_API_KEY --from platform://"
        #expect(SecretServiceTool.platformAdvice("OPENAI_API_KEY", .missingTool) == advice)
        #expect(SecretServiceTool.platformAdvice("OPENAI_API_KEY", .noSessionBus) == advice)
        #expect(SecretServiceTool.platformAdvice("OPENAI_API_KEY", .available(tool: "/usr/bin/secret-tool", environment: [:])) == "")
    }

    @Test func theLocatorNamesNoValue() {
        #expect(SecretSource.platform(variable: nil).locator == "your platform")
        #expect(SecretSource.platform(variable: "PLATFORM_KEY").locator == "your platform, through $PLATFORM_KEY")
    }
}
