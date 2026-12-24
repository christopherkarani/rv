import Foundation
import RVDomain
import RVPolicy
import Synchronization
import Testing
@testable import RVIsolation
@testable import RVSecrets

@Suite("Secret release")
struct SecretReleaseTests {
    static let start = Date(timeIntervalSince1970: 1_800_000_000)
    static let upstream = URL(string: "https://api.example.com")!

    static func environment(_ name: String, expires: Date? = nil) -> SecretDefinition {
        SecretDefinition(name: name, source: .hostEnvironment(variable: name), delivery: .environment, expires: expires)
    }

    static func gateway(_ name: String, source: SecretSource? = nil) -> SecretDefinition {
        SecretDefinition(
            name: name, source: source ?? .keychain(service: "rv.secrets", account: name),
            delivery: .gateway(SecretGatewayBinding(upstream: upstream, baseURLEnv: "\(name)_URL")))
    }

    static let oauth = gateway(
        "API", source: .oauth(OAuthSource(
            tokenURL: URL(string: "https://issuer.example.com/token")!, clientID: "c",
            refreshToken: SecretKeychainItem(service: "rv.oauth", account: "api"))))

    static let aws = SecretDefinition(
        name: "AWS_DEV", source: .awsProfile(profile: "dev"),
        delivery: .awsSigV4(AWSSigningBinding(
            upstream: URL(string: "https://s3.us-east-1.amazonaws.com")!, region: "us-east-1", service: "s3",
            endpointEnv: "AWS_ENDPOINT_URL_S3")))

    /// Counts every read, so a test can prove admission happened first.
    final class Provider: Sendable {
        let reads = Mutex(0)
        let sources = Mutex<[SecretSource]>([])
        let versions = Mutex(0)
        let prefetches = Mutex(0)
        let value: @Sendable (SecretSource) -> Result<SecretValue, SecretResolutionError>

        init(_ value: @escaping @Sendable (SecretSource) -> Result<SecretValue, SecretResolutionError>) {
            self.value = value
        }

        convenience init(text: String) {
            self.init { _ in .success(SecretValue(text)!) }
        }

        var resolver: SecretResolver {
            SecretResolver(
                resolve: { source in
                    self.reads.withLock { $0 += 1 }
                    self.sources.withLock { $0.append(source) }
                    return self.value(source)
                },
                version: { _ in
                    self.versions.withLock { $0 += 1 }
                    return "v1"
                },
                prefetch: { _ in
                    self.prefetches.withLock { $0 += 1 }
                    return [:]
                })
        }
    }

    static func policy(_ json: String) throws -> ManagedPolicyState {
        .active(ManagedPolicyBundle(
            policy: try ManagedPolicy.decode(Data(json.utf8)).get(), sha256: "", isSigned: false, directory: ""))
    }

    static func release(
        _ definitions: [SecretDefinition], to target: SecretTarget, provider: Provider,
        managed: ManagedPolicyState = .none
    ) -> Result<[ReleasedSecret], SecretRefusal> {
        SecretRelease(resolver: provider.resolver, managed: managed, now: { start })
            .release(definitions, to: target)
    }

    static func reason(_ result: Result<[ReleasedSecret], SecretRefusal>) -> SecretRefusal.Reason? {
        if case .failure(.refused(_, let reason)) = result { return reason }
        return nil
    }

    @Test(arguments: [SecretTarget.cage, .stdioServer, .header])
    func anExpiredSecretRefusesTheWholeSetBeforeAnythingIsRead(target: SecretTarget) {
        let provider = Provider(text: "v")
        let expired = Self.start.addingTimeInterval(-1)
        let result = Self.release(
            [Self.environment("FRESH"), Self.environment("OLD", expires: expired)], to: target, provider: provider)
        #expect(result.failure == .refused(secret: "OLD", .expired(at: expired)))
        #expect(provider.reads.withLock { $0 } == 0)
        #expect(provider.versions.withLock { $0 } == 0)
    }

    @Test(arguments: [SecretTarget.cage, .stdioServer, .header])
    func anInvalidPolicyReleasesNothingEvenForAnEmptySet(target: SecretTarget) {
        let provider = Provider(text: "v")
        #expect(Self.release([], to: target, provider: provider, managed: .invalid("bad signature")).failure
            == .policyInvalid("bad signature"))
        #expect(Self.release([Self.environment("A")], to: target, provider: provider, managed: .invalid("x")).failure
            == .policyInvalid("x"))
        #expect(provider.reads.withLock { $0 } == 0)
    }

    @Test func eachTargetHasItsOwnOrganizationRule() throws {
        let provider = Provider(text: "v")
        let noEnvironment = try Self.policy(#"{"version":1,"secrets":{"allowEnvironmentDelivery":false}}"#)
        func rule(_ definition: SecretDefinition, _ target: SecretTarget) -> SecretRefusal.Reason? {
            Self.reason(Self.release([definition], to: target, provider: provider, managed: noEnvironment))
        }
        #expect(rule(Self.environment("A"), .cage) == .organizationPolicy(.environmentDelivery))
        #expect(rule(Self.gateway("B"), .cage) == nil)
        // A stdio server holds the real value whatever the definition's delivery says.
        #expect(rule(Self.gateway("B"), .stdioServer) == .organizationPolicy(.environmentDelivery))
        #expect(rule(Self.environment("A"), .header) == nil)

        let keychainOnly = try Self.policy(#"{"version":1,"secrets":{"allowedSources":["keychain"]}}"#)
        for target in [SecretTarget.cage, .stdioServer, .header] {
            #expect(Self.reason(Self.release([Self.environment("A")], to: target, provider: provider, managed: keychainOnly))
                == .organizationPolicy(.source(kind: .hostEnvironment)))
        }
    }

    /// A resource profile's `keychain` entry puts a real value in the cage's
    /// environment, so it answers to the same organization rules.
    @Test func profileKeychainEntriesAnswerToOrganizationPolicy() throws {
        let entry = RuntimeResourceProfile.KeychainEntry(service: "s", account: "a", env: "OPENAI_API_KEY")
        let noEnvironment = try Self.policy(#"{"version":1,"secrets":{"allowEnvironmentDelivery":false}}"#)
        let vaultOnly = try Self.policy(#"{"version":1,"secrets":{"allowedSources":["vault"]}}"#)
        let open = try Self.policy(#"{"version":1,"secrets":{"allowedSources":["keychain"]}}"#)
        #expect(SecretOrganizationRules.profileKeychainRule(policy: noEnvironment.policy) == .environmentDelivery)
        #expect(SecretOrganizationRules.profileKeychainRule(policy: vaultOnly.policy) == .source(kind: .keychain))
        #expect(SecretOrganizationRules.profileKeychainRule(policy: open.policy) == nil)
        #expect(SecretOrganizationRules.profileKeychainRule(policy: nil) == nil)

        func refusal(_ managed: ManagedPolicyState) -> SecretLeaseError? {
            SecretLaunchBroker.profileKeychainRefusal([entry], managed: managed)
        }
        #expect(refusal(noEnvironment) == .organizationPolicy(
            SecretOrganizationRule.environmentDelivery.message(secret: "resource profile keychain entry $OPENAI_API_KEY")))
        #expect(refusal(.invalid("x")) == .organizationPolicy("invalid, so keychain entries are not staged: x"))
        #expect(refusal(.none) == nil)
        #expect(SecretLaunchBroker.profileKeychainRefusal([], managed: .invalid("x")) == nil)
    }

    @Test func gatewayOnlyValuesNeverLeaveForAServerOrHeader() {
        let provider = Provider(text: "v")
        for definition in [Self.oauth, Self.aws] {
            #expect(Self.reason(Self.release([definition], to: .stdioServer, provider: provider)) == .gatewayOnly)
            #expect(Self.reason(Self.release([definition], to: .header, provider: provider)) == .gatewayOnly)
        }
        #expect(provider.reads.withLock { $0 } == 0)
    }

    @Test func aGatewayOnlySourceIsNeverReleasedAsTextWhateverItsDelivery() {
        let awsJSON = #"{"AccessKeyId":"AKIAREAL","SecretAccessKey":"realSecretKey"}"#
        let oauthJSON = #"{"access_token":"at-REAL-oauth","expires_in":3600}"#
        let wrong: [SecretDelivery] = [.environment, Self.gateway("G").delivery]
        let cases: [(String, SecretSource, String, [SecretDelivery])] = [
            ("awsProfile", Self.aws.source, awsJSON, wrong),
            ("oauth", Self.oauth.source, oauthJSON, [.environment]),
        ]
        for (kind, source, json, deliveries) in cases {
            for delivery in deliveries {
                let provider = Provider(text: json)
                let definition = SecretDefinition(name: "S", source: source, delivery: delivery)
                let result = Self.release([definition], to: .cage, provider: provider)
                #expect(Self.reason(result) == .gatewayOnly, "\(kind) was released under \(delivery.kind) delivery")
                #expect(provider.reads.withLock { $0 } == 0)
            }
        }
    }

    @Test func aSecretValueNeverReflectsItsBytes() {
        let value = SecretValue("plain-REAL-value")!
        var dumped = ""
        dump(value, to: &dumped)
        #expect(dumped.contains("plain-REAL-value") == false)
        #expect(dumped.contains("bytes") == false)
        #expect(Mirror(reflecting: value).children.isEmpty)
        #expect(Mirror(reflecting: [value]).children.allSatisfy { Mirror(reflecting: $0.value).children.isEmpty })
    }

    @Test func anOAuthAnswerReleasesItsAccessTokenUntilTheEarlierExpiry() throws {
        let soon = Self.start.addingTimeInterval(600)
        let answer = #"{"access_token":"tok-1","expires_at":\#(Int(soon.timeIntervalSince1970))}"#
        let released = try Self.release([Self.oauth], to: .cage, provider: Provider(text: answer)).get()
        #expect(released.first?.value == SecretValue("tok-1"))
        #expect(released.first?.expires == soon)
        #expect(released.first?.version == "v1")

        let stale = #"{"access_token":"tok-1","expires_at":\#(Int(Self.start.timeIntervalSince1970) - 5)}"#
        #expect(Self.reason(Self.release([Self.oauth], to: .cage, provider: Provider(text: stale)))
            == .expired(at: Self.start.addingTimeInterval(-5)))
        #expect(Self.reason(Self.release([Self.oauth], to: .cage, provider: Provider(text: "not json"))) == .unusableToken)
    }

    @Test func anAWSProfileReleasesItsCredentialSetUntilItsExpiration() throws {
        let set = #"{"Version":1,"AccessKeyId":"AKIAEXAMPLE","SecretAccessKey":"s3cr3t","Expiration":"2027-02-01T00:00:00Z"}"#
        let released = try Self.release([Self.aws], to: .cage, provider: Provider(text: set)).get()
        #expect(released.first?.value == SecretValue(set))
        #expect(released.first?.expires == SecretExpiry.parse("2027-02-01T00:00:00Z"))
        #expect(Self.reason(Self.release([Self.aws], to: .cage, provider: Provider(text: "{}"))) == .unusableCredentials)
    }

    @Test func eachTargetHasItsOwnTextRule() throws {
        let multiline = Provider(text: "line one\nline two")
        #expect(try Self.release([Self.environment("A")], to: .stdioServer, provider: multiline).get().first?.text
            == "line one\nline two")
        #expect(Self.reason(Self.release([Self.environment("A")], to: .header, provider: multiline)) == .lineBreak)

        let large = Provider(text: String(repeating: "x", count: SecretRelease.maximumEnvironmentValueBytes + 1))
        #expect(Self.reason(Self.release([Self.environment("A")], to: .cage, provider: large)) == .unusableEnvironmentValue)
        // A gateway entry never becomes an environment variable, so the limit does not apply.
        #expect((try? Self.release([Self.gateway("B")], to: .cage, provider: large).get()) != nil)

        let binary = Provider { _ in .success(SecretValue([0xFF, 0xFE])!) }
        #expect(Self.reason(Self.release([Self.environment("A")], to: .stdioServer, provider: binary)) == .notText)
        #expect(Self.reason(Self.release([Self.environment("A")], to: .header, provider: binary)) == .notText)
    }

    @Test func onlyGatewayEntriesInACageReadAVersionMarker() throws {
        let provider = Provider(text: "v")
        _ = try Self.release([Self.environment("A"), Self.gateway("B")], to: .cage, provider: provider).get()
        #expect(provider.versions.withLock { $0 } == 1)
        _ = try Self.release([Self.gateway("B")], to: .header, provider: provider).get()
        #expect(provider.versions.withLock { $0 } == 1)
    }

    @Test func prefetchedValuesAreNotReadAgainAndAFailureNamesItsSecret() {
        let provider = Provider { _ in .failure(.notFound("gone")) }
        var resolver = provider.resolver
        resolver.prefetch = { _ in [0: .success(SecretValue("batched")!)] }
        let result = SecretRelease(resolver: resolver, managed: .none, now: { Self.start })
            .release([Self.environment("A"), Self.environment("B")], to: .cage)
        #expect(result.failure == .refused(secret: "B", .resolution(.notFound("gone"))))
        #expect(provider.reads.withLock { $0 } == 1)
    }

    // MARK: Host-side reads (scan, keep --from)

    static func scan(
        _ definition: SecretDefinition, provider: Provider, managed: ManagedPolicyState = .none
    ) -> Result<HostScan, SecretRefusal> {
        SecretRelease(resolver: provider.resolver, managed: managed, now: { start }).scanValues(definition)
    }

    static func read(
        _ source: SecretSource, named name: String, provider: Provider, managed: ManagedPolicyState = .none
    ) -> Result<SecretValue, SecretRefusal> {
        SecretRelease(resolver: provider.resolver, managed: managed, now: { start }).readSource(source, named: name)
    }

    static let clientCredentials = gateway(
        "CC", source: .oauth(OAuthSource(
            tokenURL: URL(string: "https://issuer.example.com/token")!, clientID: "c",
            clientSecret: SecretKeychainItem(service: "rv.oauth", account: "cc-secret"),
            refreshToken: SecretKeychainItem(service: "rv.oauth", account: "cc-refresh"))))

    @Test func anInvalidPolicyReadsNothingOnTheHost() {
        let provider = Provider(text: "v")
        for definition in [Self.environment("A"), Self.oauth, Self.aws] {
            #expect(Self.scan(definition, provider: provider, managed: .invalid("bad signature")).failure
                == .policyInvalid("bad signature"))
        }
        #expect(Self.read(.hostEnvironment(variable: "A"), named: "A", provider: provider, managed: .invalid("x")).failure
            == .policyInvalid("x"))
        #expect(provider.reads.withLock { $0 } == 0)
        #expect(provider.versions.withLock { $0 } == 0)
        #expect(provider.prefetches.withLock { $0 } == 0)
    }

    @Test func aForbiddenSourceIsRefusedBeforeAnyHostSideRead() throws {
        let provider = Provider(text: "v")
        let keychainOnly = try Self.policy(#"{"version":1,"secrets":{"allowedSources":["keychain"]}}"#)
        #expect(Self.scan(Self.environment("A"), provider: provider, managed: keychainOnly).failure
            == .refused(secret: "A", .organizationPolicy(.source(kind: .hostEnvironment))))
        // The rule is the definition's source kind, not the Keychain items scan reads for it.
        #expect(Self.scan(Self.oauth, provider: provider, managed: keychainOnly).failure
            == .refused(secret: "API", .organizationPolicy(.source(kind: .oauth))))
        #expect(Self.read(.hostEnvironment(variable: "A"), named: "A", provider: provider, managed: keychainOnly).failure
            == .refused(secret: "A", .organizationPolicy(.source(kind: .hostEnvironment))))
        #expect(provider.reads.withLock { $0 } == 0)
        #expect(provider.versions.withLock { $0 } == 0)
        #expect(provider.prefetches.withLock { $0 } == 0)
    }

    /// A host-side read delivers nothing, so only the source rule applies:
    /// exactly what `sourceRule` reports for the definition's source.
    @Test func hostSideReadsAnswerOnlyToTheSourceRule() throws {
        let policies = [
            try Self.policy(#"{"version":1,"secrets":{"allowEnvironmentDelivery":false}}"#),
            try Self.policy(#"{"version":1,"secrets":{"allowedSources":["keychain"]}}"#),
            try Self.policy(#"{"version":1,"secrets":{"allowedSources":["oauth","awsProfile"],"allowEnvironmentDelivery":false}}"#),
            ManagedPolicyState.none,
        ]
        for managed in policies {
            for definition in [Self.environment("A"), Self.gateway("B"), Self.oauth, Self.aws] {
                let provider = Provider(text: "v")
                let expected = SecretOrganizationRules.sourceRule(definition.source, policy: managed.policy)?
                    .message(secret: definition.name)
                var refused: String?
                if case .failure(.refused(let name, .organizationPolicy(let rule))) =
                    Self.scan(definition, provider: provider, managed: managed)
                { refused = rule.message(secret: name) }
                #expect(refused == expected, "scan of \(definition.name)")
                var readRefused: String?
                if case .failure(.refused(let name, .organizationPolicy(let rule))) =
                    Self.read(definition.source, named: definition.name, provider: provider, managed: managed)
                { readRefused = rule.message(secret: name) }
                #expect(readRefused == expected, "read of \(definition.name)")
            }
        }
    }

    @Test func scanningAnOAuthSecretReadsItsKeychainCredentialsAndNeverMints() throws {
        let provider = Provider { source in
            guard case .keychain(_, let account) = source else { return .failure(.failed("minted")) }
            return .success(SecretValue("value-\(account)")!)
        }
        let scan = try Self.scan(Self.clientCredentials, provider: provider).get()
        #expect(scan == HostScan(
            values: [SecretValue("value-cc-refresh")!, SecretValue("value-cc-secret")!], unreadable: []))
        #expect(provider.sources.withLock { $0 } == [
            .keychain(service: "rv.oauth", account: "cc-refresh"), .keychain(service: "rv.oauth", account: "cc-secret"),
        ])
    }

    @Test func scanningAnOAuthSecretWithoutAClientSecretReadsOnlyTheRefreshToken() throws {
        let provider = Provider(text: "rt")
        #expect(try Self.scan(Self.oauth, provider: provider).get()
            == HostScan(values: [SecretValue("rt")!], unreadable: []))
        #expect(provider.sources.withLock { $0 } == [.keychain(service: "rv.oauth", account: "api")])
    }

    /// One unreadable credential does not hide the other from the scan.
    @Test func anUnreadableOAuthCredentialStillScansTheOther() throws {
        let provider = Provider { source in
            source == .keychain(service: "rv.oauth", account: "cc-secret")
                ? .failure(.notFound("cc-secret")) : .success(SecretValue("rt")!)
        }
        #expect(try Self.scan(Self.clientCredentials, provider: provider).get()
            == HostScan(values: [SecretValue("rt")!], unreadable: [.resolution(.notFound("cc-secret"))]))
        #expect(provider.reads.withLock { $0 } == 2)
    }

    @Test func scanningAnAWSProfileLooksForEachCredential() throws {
        let set = #"{"Version":1,"AccessKeyId":"AKIAEXAMPLE","SecretAccessKey":"s3cr3t","SessionToken":"tok"}"#
        #expect(try Self.scan(Self.aws, provider: Provider(text: set)).get() == HostScan(
            values: [SecretValue("AKIAEXAMPLE")!, SecretValue("s3cr3t")!, SecretValue("tok")!], unreadable: []))
        #expect(try Self.scan(Self.aws, provider: Provider(text: "{}")).get()
            == HostScan(values: [], unreadable: [.unusableCredentials]))
    }

    @Test func aPlainSecretScansAndReadsItsValue() throws {
        let provider = Provider(text: "plain")
        #expect(try Self.scan(Self.environment("A"), provider: provider).get()
            == HostScan(values: [SecretValue("plain")!], unreadable: []))
        #expect(try Self.read(.hostEnvironment(variable: "A"), named: "A", provider: provider).get() == SecretValue("plain"))
        #expect(provider.sources.withLock { $0 } == [.hostEnvironment(variable: "A"), .hostEnvironment(variable: "A")])
    }

    @Test func aProviderFailureIsUnreadableToAScanAndRefusesAReadSource() throws {
        let provider = Provider { _ in .failure(.notFound("gone")) }
        #expect(try Self.scan(Self.environment("A"), provider: provider).get()
            == HostScan(values: [], unreadable: [.resolution(.notFound("gone"))]))
        #expect(Self.read(.hostEnvironment(variable: "A"), named: "A", provider: provider).failure
            == .refused(secret: "A", .resolution(.notFound("gone"))))
    }
}

extension Result {
    fileprivate var failure: Failure? {
        if case .failure(let failure) = self { return failure }
        return nil
    }
}
