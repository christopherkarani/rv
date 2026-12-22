#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVHistory
import RVIsolation
import RVPolicy
import RVTheme
import Synchronization
import Testing
@testable import RVCLI
@testable import RVSecrets
import ArgumentParser
import RVDomain

final class FakeKeychain: Sendable {
    let items = Mutex<[String: Data]>([:])

    var writer: SecretKeychainWriter {
        SecretKeychainWriter(
            store: { service, account, value in
                self.items.withLock { $0["\(service)/\(account)"] = value }
                return true
            },
            delete: { service, account in
                _ = self.items.withLock { $0.removeValue(forKey: "\(service)/\(account)") }
                return true
            })
    }

    /// Resolves rv.secrets items from this store, host variables from `host`.
    func resolver(host: [String: String] = [:]) -> SecretResolver {
        SecretResolver { source in
            let missing = SecretResolutionError.notFound(source.locator)
            switch source {
            case .keychain(let service, let account):
                guard let data = self.items.withLock({ $0["\(service)/\(account)"] }) else { return .failure(missing) }
                return Self.value(Array(data), from: "keychain item \(service) / \(account)")
            case .hostEnvironment(let variable):
                guard let text = host[variable] else { return .failure(missing) }
                return Self.value(Array(text.utf8), from: "host variable \(variable)")
            default:
                return .failure(.providerUnavailable("fake"))
            }
        } version: { source in
            // Metadata only, as the live Keychain reads a modification date.
            guard case .keychain(let service, let account) = source else { return nil }
            return self.items.withLock { $0["\(service)/\(account)"] == nil ? nil : "present" }
        }
    }

    /// A copy of `SecretResolver.value` (internal to RVIsolation), with the
    /// live origins above: trailing CR/LF trimmed, then 1 byte to 16 KiB with no NUL.
    private static func value(_ bytes: [UInt8], from origin: String) -> Result<SecretValue, SecretResolutionError> {
        var trimmed = bytes
        while let last = trimmed.last, last == 10 || last == 13 { trimmed.removeLast() }
        guard let value = SecretValue(trimmed) else {
            return .failure(.invalidValue("\(origin) is empty, larger than 16 KiB, or contains NUL"))
        }
        return .success(value)
    }
}

struct SecretsCLIFixture {
    let directory: URL
    let keychain = FakeKeychain()

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-secrets-cli-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func environment(host: [String: String] = [:]) -> SecretsEnvironment {
        SecretsEnvironment(configDirectory: directory, resolver: keychain.resolver(host: host), keychain: keychain.writer)
    }

    func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    func writeProfiles(_ json: String) throws {
        let file = directory.appendingPathComponent("runtime-resources.json")
        try Data(json.utf8).write(to: file)
        chmod(file.path, 0o600)
    }

    var secretsFile: URL { directory.appendingPathComponent("secrets.json") }
}

@Suite("SecretsCommand")
struct SecretsCommandTests {
    @Test func listWithNothingConfiguredExplainsHowToStart() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let configuration = try SecretsRun.configuration(fixture.environment()).get()
        let text = SecretsRun.listText(SecretsRun.list(configuration, profiles: []))
        #expect(text == "> Nothing here yet. Add one: rv secrets add NAME\n")
    }

    @Test func setDefinesANewGatewaySecretAndStoresTheValueInTheKeychain() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        let text = try SecretsRun.set(
            name: "OPENAI_API_KEY", value: Data("sk-real-value-123".utf8),
            definition: .gateway(upstream: "https://api.openai.com/v1/", baseURLEnv: "OPENAI_BASE_URL",
                                 placeholderPrefix: "sk-"),
            agents: ["codex"], description: "model calls", environment: environment
        ).get()
        #expect(text.hasPrefix(
            "✓ Stored OPENAI_API_KEY in \(SecretKeychain.storeName) (rv.secrets).\n"
                + "  Delivery: gateway → api.openai.com via $OPENAI_BASE_URL; commands get a stand-in, never the value.\n"))
        // An agents filter keeps it out of `rv run`: a profile is the way in.
        #expect(text.hasSuffix("> Use it: add \"OPENAI_API_KEY\" to a profile's \"secrets\" in runtime-resources.json\n"))
        #expect(fixture.keychain.items.withLock { $0["rv.secrets/OPENAI_API_KEY"] } == Data("sk-real-value-123".utf8))

        var info = stat()
        #expect(stat(fixture.secretsFile.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
        let saved = try String(contentsOf: fixture.secretsFile, encoding: .utf8)
        #expect(saved.contains("sk-real-value-123") == false)
        let configuration = try SecretsRun.configuration(environment).get()
        let secret = try #require(configuration.secret(named: "OPENAI_API_KEY"))
        #expect(secret.source == .keychain(service: "rv.secrets", account: "OPENAI_API_KEY"))
        #expect(secret.agents == ["codex"])
        guard case .gateway(let binding) = secret.delivery else {
            Issue.record("expected gateway delivery")
            return
        }
        #expect(binding.upstream.absoluteString == "https://api.openai.com/v1")
        #expect(binding.placeholderPrefix == "sk-")

        let update = SecretsRun.set(
            name: "OPENAI_API_KEY", value: Data("sk-rotated".utf8), definition: nil, agents: [], description: nil,
            environment: environment)
        #expect((try? update.get()) != nil)
        #expect(fixture.keychain.items.withLock { $0["rv.secrets/OPENAI_API_KEY"] } == Data("sk-rotated".utf8))
    }

    @Test func setStoresGatewaySurfacesFromFlagsOrDefaults() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        #expect(SecretsRun.surfaces(["query", "header"]) == .success([.header, .query]))
        #expect(SecretsRun.surfaces([]) == .success(nil))
        #expect(SecretsRun.surfaces(["body"])
            == .failure("--surface must be header, query, or path, not body"))
        let explicit = SecretsRun.definitionForSet(
            name: "ACME_KEY", isNew: true, gateway: "https://api.acme.example", baseURLEnv: "ACME_URL",
            placeholderPrefix: "", environment: false, surfaces: [.query])
        #expect(explicit.definition == .gateway(
            upstream: "https://api.acme.example", baseURLEnv: "ACME_URL", placeholderPrefix: "", surfaces: [.query]))
        let known = SecretsRun.definitionForSet(
            name: "GITHUB_TOKEN", isNew: true, gateway: nil, baseURLEnv: nil, placeholderPrefix: "",
            environment: false, surfaces: [.header, .path])
        _ = try SecretsRun.set(
            name: "ACME_KEY", value: Data("acme-1234".utf8), definition: explicit.definition, agents: [],
            description: nil, environment: environment).get()
        _ = try SecretsRun.set(
            name: "GITHUB_TOKEN", value: Data("ghp-1234".utf8), definition: known.definition, agents: [],
            description: nil, environment: environment).get()
        _ = try SecretsRun.set(
            name: "OPENAI_API_KEY", value: Data("sk-1234".utf8),
            definition: SecretsRun.definitionForSet(
                name: "OPENAI_API_KEY", isNew: true, gateway: nil, baseURLEnv: nil, placeholderPrefix: "",
                environment: false).definition,
            agents: [], description: nil, environment: environment).get()
        let configuration = try SecretsRun.configuration(environment).get()
        func surfaces(_ name: String) -> Set<GatewaySurface>? {
            guard case .gateway(let binding) = configuration.secret(named: name)?.delivery else { return nil }
            return binding.surfaces
        }
        #expect(surfaces("ACME_KEY") == [.query])
        #expect(surfaces("GITHUB_TOKEN") == [.header, .path])
        #expect(surfaces("OPENAI_API_KEY") == [.header])
    }

    @Test func setStoresAllowRulesAndNotesWhenThereAreNone() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        let allow = try SecretsRun.allowances(["github-read", "POST /graphql"]).get()
        #expect(allow == [.preset(.githubRead), .rule(try #require(GatewayAccessRule(methods: ["POST"], path: "/graphql")))])
        guard case .failure(let failure) = SecretsRun.allowances(["GET /a/../b"]) else {
            Issue.record("a traversal glob must be refused")
            return
        }
        #expect(failure.message.contains("--allow must be a preset (read-only, github-clone, github-read, github-push)"))
        let scoped = SecretsRun.definitionForSet(
            name: "GITHUB_TOKEN", isNew: true, gateway: nil, baseURLEnv: nil, placeholderPrefix: "",
            environment: false, allow: allow)
        let text = try SecretsRun.set(
            name: "GITHUB_TOKEN", value: Data("ghp-1234".utf8), definition: scoped.definition, agents: [],
            description: nil, environment: environment).get()
        #expect(text.contains("note:") == false)
        guard case .gateway(let binding) = try SecretsRun.configuration(environment).get()
            .secret(named: "GITHUB_TOKEN")?.delivery
        else {
            Issue.record("expected gateway delivery")
            return
        }
        #expect(binding.allow == allow)

        let open = try SecretsRun.set(
            name: "ACME_KEY", value: Data("acme-1234".utf8),
            definition: .gateway(upstream: "https://api.acme.example", baseURLEnv: "ACME_URL", placeholderPrefix: ""),
            agents: [], description: nil, environment: environment).get()
        #expect(open.hasSuffix(
            "note: ACME_KEY may be used with any method and path on api.acme.example; narrow it with --allow, e.g. --allow read-only.\n"
                + "> Use it: rv run --secret ACME_KEY -- <command>\n"))
        let rotated = try SecretsRun.set(
            name: "ACME_KEY", value: Data("acme-5678".utf8), definition: nil, agents: [], description: nil,
            environment: environment).get()
        #expect(rotated.contains("note:") == false)
    }

    @Test func setRefusesAmbiguousOrForeignSecrets() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        #expect(SecretsRun.set(
            name: "NEW", value: Data("v-12345678".utf8), definition: nil, agents: [], description: nil,
            environment: environment) == .failure("NEW is new: pass --gateway URL --base-url-env VAR, or --environment"))
        #expect(SecretsRun.set(
            name: "NEW", value: Data(), definition: .environment, agents: [], description: nil,
            environment: environment) == .failure("the value must be 1 byte to 16 KiB with no NUL bytes"))
        guard case .failure(let failure) = SecretsRun.set(
            name: "BAD", value: Data("v".utf8),
            definition: .gateway(upstream: "http://plain.example", baseURLEnv: "BAD_URL", placeholderPrefix: ""),
            agents: [], description: nil, environment: environment)
        else {
            Issue.record("http upstream must be refused")
            return
        }
        #expect(failure.message.contains("must be an https URL"))
        #expect(fixture.keychain.items.withLock { $0.isEmpty })

        try Data(#"{"version":1,"secrets":[{"name":"GH","source":{"hostEnvironment":{"variable":"GH"}},"delivery":{"environment":{}}}]}"#.utf8)
            .write(to: fixture.secretsFile)
        chmod(fixture.secretsFile.path, 0o600)
        #expect(SecretsRun.set(
            name: "GH", value: Data("v".utf8), definition: nil, agents: [], description: nil,
            environment: environment)
            == .failure("GH reads from host $GH; rv secrets add only stores values it reads from rv.secrets"))
    }

    @Test func setStoresExpiryAndRefreshAndUpdatesThemWhenTheValueRotates() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        let now = try #require(SecretExpiry.parse("2026-11-01T12:00:00Z"))
        let gateway = SecretsRun.Definition.gateway(
            upstream: "https://api.acme.example", baseURLEnv: "ACME_URL", placeholderPrefix: "")
        let december = try #require(SecretExpiry.parse("2026-12-31"))
        _ = try SecretsRun.set(
            name: "ACME_KEY", value: Data("acme-12345678".utf8), definition: gateway, agents: [], description: nil,
            environment: environment, expires: .some(december), refresh: .some(SecretRefreshInterval("15m")), now: now
        ).get()
        var secret = try #require(try SecretsRun.configuration(environment).get().secret(named: "ACME_KEY"))
        #expect(secret.expires == december)
        #expect(secret.refresh?.text == "15m")

        // Rotating the value may move the expiry; flags left out keep what is on file.
        let january = try #require(SecretExpiry.parse("2027-01-31T09:00:00Z"))
        _ = try SecretsRun.set(
            name: "ACME_KEY", value: Data("acme-87654321".utf8), definition: nil, agents: [], description: nil,
            environment: environment, expires: .some(january), now: now
        ).get()
        secret = try #require(try SecretsRun.configuration(environment).get().secret(named: "ACME_KEY"))
        #expect(secret.expires == january)
        #expect(secret.refresh?.text == "15m")
        #expect(fixture.keychain.items.withLock { $0["rv.secrets/ACME_KEY"] } == Data("acme-87654321".utf8))

        _ = try SecretsRun.set(
            name: "ACME_KEY", value: Data("acme-87654321".utf8), definition: nil, agents: [], description: nil,
            environment: environment, expires: .some(nil), refresh: .some(nil), now: now
        ).get()
        secret = try #require(try SecretsRun.configuration(environment).get().secret(named: "ACME_KEY"))
        #expect(secret.expires == nil)
        #expect(secret.refresh == nil)

        let past = try #require(SecretExpiry.parse("2026-10-31"))
        #expect(SecretsRun.set(
            name: "ACME_KEY", value: Data("acme-0000".utf8), definition: nil, agents: [], description: nil,
            environment: environment, expires: .some(past), now: now)
            == .failure("--expires 2026-10-31 is already past"))
        #expect(fixture.keychain.items.withLock { $0["rv.secrets/ACME_KEY"] } == Data("acme-87654321".utf8))
        guard case .failure(let failure) = SecretsRun.set(
            name: "GH_TOKEN", value: Data("ghp-12345678".utf8), definition: .environment, agents: [],
            description: nil, environment: environment, refresh: .some(SecretRefreshInterval("1h")), now: now)
        else {
            Issue.record("refresh must be refused for environment delivery")
            return
        }
        #expect(failure.message.contains("refresh applies to gateway delivery"))
        #expect(fixture.keychain.items.withLock { $0["rv.secrets/GH_TOKEN"] } == nil)
    }

    @Test func expiresAndRefreshFlagsParseStrictly() throws {
        #expect(SecretsRun.expiry(nil) == .success(nil))
        #expect(SecretsRun.expiry("none") == .success(.some(nil)))
        #expect(SecretsRun.expiry("2026-12-31") == .success(.some(SecretExpiry.parse("2026-12-31"))))
        #expect(SecretsRun.expiry("12/31/2026") == .failure(
            "--expires must be an ISO-8601 date (2026-12-31), a date-time with a zone (2026-12-31T18:00:00Z), or none"))
        #expect(SecretsRun.refresh(nil) == .success(nil))
        #expect(SecretsRun.refresh("none") == .success(.some(nil)))
        #expect(SecretsRun.refresh("15m") == .success(.some(SecretRefreshInterval("15m"))))
        #expect(SecretsRun.refresh("10s") == .failure(
            "--refresh must be a whole number of s, m, h, or d from 1m to 30d, such as 15m, or none"))

        let parsed = try SecretsSet.parse(["ACME_KEY", "--expires", "2026-12-31", "--refresh", "15m"])
        #expect(parsed.expires == "2026-12-31")
        #expect(parsed.refresh == "15m")
        #expect(throws: (any Error).self) { try SecretsSet.parse(["ACME_KEY", "--expires", "soon"]) }
        #expect(throws: (any Error).self) { try SecretsSet.parse(["ACME_KEY", "--refresh", "5s"]) }
        #expect(throws: (any Error).self) { try SecretsSet.parse(["ACME_KEY", "--environment", "--refresh", "15m"]) }
    }

    @Test func listAndDescribeShowExpiryAndWarnWithinAWeek() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        let now = try #require(SecretExpiry.parse("2026-11-01T12:00:00Z"))
        for (name, expires) in [("SOON", "2026-11-04"), ("LATER", "2026-12-31"), ("TODAY", "2026-11-02")] {
            let gateway = SecretsRun.Definition.gateway(
                upstream: "https://api.acme.example", baseURLEnv: "\(name)_URL", placeholderPrefix: "")
            _ = try SecretsRun.set(
                name: name, value: Data("value-12345678".utf8), definition: gateway, agents: [], description: nil,
                environment: environment, expires: .some(SecretExpiry.parse(expires)),
                refresh: name == "SOON" ? .some(SecretRefreshInterval("15m")) : nil, now: now
            ).get()
        }
        _ = try SecretsRun.set(
            name: "GONE", value: Data("value-12345678".utf8), definition: .environment, agents: [], description: nil,
            environment: environment, now: now
        ).get()
        var configuration = try SecretsRun.configuration(environment).get()
        configuration.secrets[3].expires = SecretExpiry.parse("2026-10-30")
        _ = configuration.write(configDirectory: fixture.directory)

        let report = SecretsRun.list(configuration, profiles: [], now: now)
        #expect(report.secrets.map(\.expires) == ["2026-11-04", "2026-12-31", "2026-11-02", "2026-10-30"])
        #expect(report.secrets.map(\.refresh) == ["15m", nil, nil, nil])
        #expect(report.warnings == [
            "SOON expires in 2 days (2026-11-04); rotate it with rv secrets add SOON --expires DATE",
            "TODAY expires within a day (2026-11-02); rotate it with rv secrets add TODAY --expires DATE",
            "GONE expired at 2026-10-30; launches that use it fail until it is rotated",
        ])
        let text = SecretsRun.listText(report)
        #expect(text.contains("expires: 2026-11-04  refresh: 15m"))
        #expect(text.contains("warning: SOON expires in 2 days"))

        let described = SecretsRun.describe(configuration, now: now)
        #expect(described.secrets.map(\.expires) == ["2026-11-04", "2026-12-31", "2026-11-02", "2026-10-30"])
        #expect(described.warnings == report.warnings)
        let describedText = SecretsRun.describeText(described)
        #expect(describedText.contains("SOON  keychain  gateway\n  surfaces: header\n  allow: any method and path\n"
            + "  expires: 2026-11-04\n  refresh: 15m\n"))
        #expect(describedText.contains("warning: GONE expired at 2026-10-30"))
    }

    @Test func listShowsSourcesDeliveryProfilesAndDanglingReferences() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        _ = SecretsRun.set(
            name: "OPENAI_API_KEY", value: Data("sk-x-12345678".utf8),
            definition: .gateway(upstream: "https://api.openai.com", baseURLEnv: "OPENAI_BASE_URL", placeholderPrefix: ""),
            agents: [], description: nil, environment: environment)
        _ = SecretsRun.set(
            name: "GH_TOKEN", value: Data("ghp-12345678".utf8), definition: .environment, agents: [],
            description: nil, environment: environment)
        try fixture.writeProfiles("""
            {"version":1,"profiles":[{"id":"default","projects":["/tmp"],"executableLinks":[],"readFiles":[],"readTrees":[],"writeTrees":[],"credentials":[],"environment":[],"secrets":["OPENAI_API_KEY","MISSING"]}]}
            """)
        let report = SecretsRun.list(
            try SecretsRun.configuration(environment).get(), profiles: SecretsRun.profiles(environment))
        #expect(report.secrets.map(\.name) == ["OPENAI_API_KEY", "GH_TOKEN"])
        #expect(report.secrets[0].profiles == ["default"])
        #expect(report.secrets[0].weaker == false)
        #expect(report.secrets[1].weaker)
        #expect(report.warnings == ["profile default lists MISSING, which secrets.json does not define"])
        let text = SecretsRun.listText(report)
        #expect(text.contains("OPENAI_API_KEY  keychain rv.secrets/OPENAI_API_KEY  gateway → api.openai.com via $OPENAI_BASE_URL  profiles: default"))
        #expect(text.contains("GH_TOKEN        keychain rv.secrets/GH_TOKEN  environment (real value in the cage)  profiles: -  [weaker]"))
        #expect(text.contains("warning: profile default lists MISSING"))
        #expect(text.contains("sk-x-12345678") == false)
    }

    @Test func listAndDescribeShowGatewaySurfacesAndAllowRules() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        _ = SecretsRun.set(
            name: "GITHUB_TOKEN", value: Data("ghp-12345678".utf8),
            definition: .gateway(
                upstream: "https://api.github.com", baseURLEnv: "GITHUB_API_URL", placeholderPrefix: "",
                surfaces: [.header, .query], allow: try SecretsRun.allowances(["github-read", "POST,PUT /graphql"]).get()),
            agents: [], description: nil, environment: environment)
        _ = SecretsRun.set(
            name: "ACME_KEY", value: Data("acme-12345678".utf8),
            definition: .gateway(upstream: "https://api.acme.example", baseURLEnv: "ACME_URL", placeholderPrefix: ""),
            agents: [], description: nil, environment: environment)
        _ = SecretsRun.set(
            name: "GH_TOKEN", value: Data("ghp-87654321".utf8), definition: .environment, agents: [],
            description: nil, environment: environment)
        let configuration = try SecretsRun.configuration(environment).get()
        let report = SecretsRun.list(configuration, profiles: [])
        #expect(report.secrets.map(\.surfaces) == [["header", "query"], ["header"], nil])
        #expect(report.secrets.map(\.allow) == [["github-read", "POST,PUT /graphql"], [], nil])
        let text = SecretsRun.listText(report)
        #expect(text.contains("profiles: -  surfaces: header,query  allow: github-read; POST,PUT /graphql\n"))
        #expect(text.contains("profiles: -  surfaces: header  allow: any method and path\n"))
        #expect(text.contains("GH_TOKEN") && text.contains("[weaker]\n"))

        let described = SecretsRun.describe(configuration)
        #expect(described.secrets.map(\.surfaces) == [["header", "query"], ["header"], nil])
        #expect(described.secrets.map(\.allow) == [["github-read", "POST,PUT /graphql"], [], nil])
        let describedText = SecretsRun.describeText(described)
        #expect(describedText.contains("GITHUB_TOKEN  keychain  gateway\n  surfaces: header,query\n  allow: github-read; POST,PUT /graphql\n"))
        #expect(describedText.contains("ACME_KEY  keychain  gateway\n  surfaces: header\n  allow: any method and path\n"))
        #expect(describedText.contains("ghp-") == false)
    }

    @Test func checkShowsFingerprintsNeverValues() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        try Data("""
            {"version":1,"secrets":[
              {"name":"GOOD","source":{"hostEnvironment":{"variable":"GOOD_SRC"}},"delivery":{"environment":{}}},
              {"name":"GONE","source":{"hostEnvironment":{"variable":"GONE_SRC"}},"delivery":{"environment":{}}}
            ]}
            """.utf8).write(to: fixture.secretsFile)
        chmod(fixture.secretsFile.path, 0o600)
        let environment = fixture.environment(host: ["GOOD_SRC": "value-good-123"])
        let configuration = try SecretsRun.configuration(environment).get()
        let rows = try SecretsRun.check(configuration, names: [], environment: environment).get()
        #expect(rows.map(\.ok) == [true, false])
        #expect(rows[0].fingerprint?.count == 16)
        #expect(rows[1].error == "not found: host $GONE_SRC")
        let text = SecretsRun.checkText(rows)
        #expect(text.contains("ok    GOOD  fingerprint \(rows[0].fingerprint ?? "")  host $GOOD_SRC"))
        #expect(text.contains("FAIL  GONE  not found: host $GONE_SRC  host $GONE_SRC"))
        #expect(text.contains("value-good-123") == false)
        let again = try SecretsRun.check(configuration, names: ["GOOD"], environment: environment).get()
        #expect(again.first?.fingerprint == rows[0].fingerprint)
        #expect(SecretsRun.check(configuration, names: ["NOPE"], environment: environment)
            == .failure("NOPE is not defined in secrets.json"))
    }

    @Test func checkFailsAnExpiredSecretAsALaunchWould() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        try Data("""
            {"version":1,"secrets":[
              {"name":"OLD","source":{"hostEnvironment":{"variable":"OLD_SRC"}},"delivery":{"environment":{}},
               "expires":"2026-01-01"}
            ]}
            """.utf8).write(to: fixture.secretsFile)
        chmod(fixture.secretsFile.path, 0o600)
        var environment = fixture.environment(host: ["OLD_SRC": "value-old-123"])
        environment.now = { SecretExpiry.parse("2026-06-01")! }
        let configuration = try SecretsRun.configuration(environment).get()
        let rows = try SecretsRun.check(configuration, names: [], environment: environment).get()
        #expect(rows.map(\.ok) == [false])
        #expect(rows.first?.error == "expired at \(SecretExpiry.text(SecretExpiry.parse("2026-01-01")!))")
        #expect(rows.first?.fingerprint == nil)
    }

    /// The definition is written (and recorded) before the value is
    /// stored: a change the audit log cannot hold leaves the keychain alone.
    @Test func setWhenTheChangeCannotBeRecordedStoresNoValue() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        try FileManager.default.createDirectory(
            at: fixture.directory.appendingPathComponent("audit.jsonl"), withIntermediateDirectories: true)
        let result = SecretsRun.set(
            name: "GH_TOKEN", value: Data("ghp-12345678".utf8), definition: .environment, agents: [],
            description: nil, environment: fixture.environment())
        guard case .failure(let failure) = result else {
            Issue.record("an unrecordable new definition was stored")
            return
        }
        #expect(failure.exitCode == ConfigChangeRefusal.exitCode(.logUnavailable))
        #expect(fixture.keychain.items.withLock { $0.isEmpty })
        #expect(FileManager.default.fileExists(atPath: fixture.secretsFile.path) == false)
    }

    /// An existing secret takes its value first: a store that fails leaves
    /// the old value under its old expiry, never the old value under a
    /// later one.
    @Test func setOnAnExistingSecretWhoseValueCannotBeStoredKeepsTheExpiry() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let now = Date()
        let soon = now.addingTimeInterval(86_400)
        _ = try SecretsRun.set(
            name: "GH_TOKEN", value: Data("ghp-12345678".utf8), definition: .environment, agents: [],
            description: nil, environment: fixture.environment(), expires: .some(soon), now: now
        ).get()
        let refusing = SecretsEnvironment(
            configDirectory: fixture.directory, resolver: fixture.keychain.resolver(),
            keychain: SecretKeychainWriter(store: { _, _, _ in false }, delete: { _, _ in true }))
        let rotated = SecretsRun.set(
            name: "GH_TOKEN", value: Data("ghp-87654321".utf8), definition: nil, agents: [], description: nil,
            environment: refusing, expires: .some(now.addingTimeInterval(30 * 86_400)), now: now)
        #expect((try? rotated.get()) == nil)
        let kept = try #require(try SecretsRun.configuration(fixture.environment()).get().secret(named: "GH_TOKEN"))
        #expect(kept.expires.map { Int($0.timeIntervalSince1970) } == Int(soon.timeIntervalSince1970))
        #expect(fixture.keychain.items.withLock { $0["rv.secrets/GH_TOKEN"] } == Data("ghp-12345678".utf8))
    }

    /// A new value for a key rv holds changes no definition, so the swap is
    /// recorded on its own: the name and who approved it, never the value.
    @Test func aSwappedKeyIsRecordedByName() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        _ = try SecretsRun.set(
            name: "GH_TOKEN", value: Data("ghp-12345678".utf8), definition: .environment, agents: [],
            description: nil, environment: environment).get()
        _ = try SecretsRun.set(
            name: "GH_TOKEN", value: Data("ghp-87654321".utf8), definition: nil, agents: [], description: nil,
            environment: environment, by: .testOwner).get()
        #expect(fixture.keychain.items.withLock { $0["rv.secrets/GH_TOKEN"] } == Data("ghp-87654321".utf8))
        let events = AuditLedger(configDirectory: fixture.directory).events(AuditFilter(kinds: ["config.changed"]))
        #expect(events.map(\.subject) == ["secrets", "secrets.value"])
        #expect(events.last?.detail == [
            "setting": "secrets.value", "prior": "stored", "new": "replaced", "changed": "GH_TOKEN",
            "direction": "loosening", "authorized_by": OwnerConfirmation.testAuthorization,
        ])
        let raw = try String(contentsOf: fixture.directory.appendingPathComponent("audit.jsonl"), encoding: .utf8)
        #expect(raw.contains("ghp-") == false)
    }

    /// A swap nobody approved, or that the log cannot hold, keeps the old value.
    @Test func aSwapThatIsRefusedKeepsTheOldKey() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        _ = try SecretsRun.set(
            name: "GH_TOKEN", value: Data("ghp-12345678".utf8), definition: .environment, agents: [],
            description: nil, environment: environment).get()
        func swap(by authority: borrowing ChangeAuthority) -> CommandFailure? {
            let result = SecretsRun.set(
                name: "GH_TOKEN", value: Data("ghp-87654321".utf8), definition: nil, agents: [], description: nil,
                environment: environment, by: authority)
            guard case .failure(let failure) = result else { return nil }
            return failure
        }
        #expect(swap(by: .notAsked)?.exitCode == OwnerConfirmation.refusalExitCode)
        let log = fixture.directory.appendingPathComponent("audit.jsonl")
        try FileManager.default.removeItem(at: log)
        try FileManager.default.createDirectory(at: log, withIntermediateDirectories: true)
        #expect(swap(by: .testOwner)?.exitCode == ConfigChangeRefusal.exitCode(.logUnavailable))
        #expect(fixture.keychain.items.withLock { $0["rv.secrets/GH_TOKEN"] } == Data("ghp-12345678".utf8))
    }

    /// An expiry is stored to the whole second at or before the one given,
    /// never after: the ISO-8601 formatter rounds to the millisecond before
    /// it drops the fraction, so 46.9995 s used to be written as 47 s.
    @Test(arguments: [0.9, 0.9995, 0.99999])
    func aFractionalExpiryIsStoredRoundedDown(fraction: Double) throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let wholeSecond = 1_795_147_246.0
        let expiry = Date(timeIntervalSince1970: wholeSecond + fraction)
        #expect(SecretExpiry.text(expiry) == "2026-11-20T04:00:46Z")
        _ = try SecretsRun.set(
            name: "GH_TOKEN", value: Data("ghp-12345678".utf8), definition: .environment, agents: [],
            description: nil, environment: fixture.environment(), expires: .some(expiry),
            now: Date(timeIntervalSince1970: wholeSecond - 86_400)
        ).get()
        let stored = try #require(try SecretsRun.configuration(fixture.environment()).get().secret(named: "GH_TOKEN"))
        #expect(stored.expires == Date(timeIntervalSince1970: wholeSecond))
    }

    /// The fixture's config directory with a keychain that stores nothing,
    /// as on a Linux host with no session bus.
    private func refusingStore(_ fixture: SecretsCLIFixture) -> SecretsEnvironment {
        SecretsEnvironment(
            configDirectory: fixture.directory, resolver: fixture.keychain.resolver(),
            keychain: SecretKeychainWriter(store: { _, _, _ in false }, delete: { _, _ in true }))
    }

    /// `set`'s refusal for flags that would change an existing secret.
    static func alreadyDefined(_ name: String) -> CommandFailure {
        CommandFailure(
            "\(name) is already defined; `rv secrets add \(name)` with no flags other than --expires, --refresh or "
                + "--resource-profile replaces its value; edit secrets.json to change anything else")
    }

    /// A first set whose value cannot be stored has already written its
    /// definition. The same command run again stores the value under that
    /// definition, changes nothing in secrets.json and defines nothing twice.
    @Test func setRerunAfterAFailedStoreStoresTheValueUnderTheSameGatewayDefinition() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let now = try #require(SecretExpiry.parse("2026-11-01T12:00:00Z"))
        let december = try #require(SecretExpiry.parse("2026-12-31"))
        let gateway = SecretsRun.Definition.gateway(
            upstream: "https://api.acme.example/v1/", baseURLEnv: "ACME_URL", placeholderPrefix: "acme-",
            surfaces: [.header, .query], allow: try SecretsRun.allowances(["read-only"]).get(),
            binaries: ["/usr/bin/curl"])
        func setAcme(_ environment: SecretsEnvironment) -> Result<String, CommandFailure> {
            SecretsRun.set(
                name: "ACME_KEY", value: Data("acme-12345678".utf8), definition: gateway, agents: ["codex"],
                description: "acme calls", environment: environment, expires: .some(december),
                refresh: .some(SecretRefreshInterval("15m")), now: now)
        }
        guard case .failure(let failure) = setAcme(refusingStore(fixture)) else {
            Issue.record("a value that could not be stored was reported stored")
            return
        }
        #expect(failure.message.hasPrefix("could not store ACME_KEY \(SecretKeychainWriter.storeFailureSuffix)"))
        #expect(fixture.keychain.items.withLock { $0.isEmpty })
        let defined = try Data(contentsOf: fixture.secretsFile)
        #expect(try SecretsRun.configuration(fixture.environment()).get().secret(named: "ACME_KEY") != nil)

        let text = try setAcme(fixture.environment()).get()
        #expect(text.hasPrefix("✓ Stored ACME_KEY in \(SecretKeychain.storeName) (rv.secrets)."))
        #expect(fixture.keychain.items.withLock { $0["rv.secrets/ACME_KEY"] } == Data("acme-12345678".utf8))
        #expect(try Data(contentsOf: fixture.secretsFile) == defined)
        // Only the first run changed a definition; the re-run records the value it stored.
        let recorded = AuditLedger(configDirectory: fixture.directory).events(AuditFilter(kinds: ["config.changed"]))
        #expect(recorded.map(\.subject) == ["secrets", "secrets.value"])
        #expect(recorded.last?.detail["prior"] == "unknown")
    }

    /// S1: the success line ends with how to use the secret, ready to copy.
    @Test func setEndsWithTheRVRunLine() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let text = try SecretsRun.set(
            name: "OPENAI_API_KEY", value: Data("sk-real-value-123".utf8),
            definition: .gateway(upstream: "https://api.openai.com/v1/", baseURLEnv: "OPENAI_BASE_URL",
                                 placeholderPrefix: "sk-"),
            agents: [], description: nil, environment: fixture.environment()
        ).get()
        #expect(text.hasSuffix("> Use it: rv run --secret OPENAI_API_KEY -- <command>\n"))
        #expect(text.contains("runtime-resources.json") == false)
        #expect(text.contains("sk-real-value-123") == false)
        // Lines the command adds after set (profile wiring) go above it.
        let wired = SecretsRun.insertingBeforeNextStep("Wired OPENAI_API_KEY into profile main.\n", into: text)
        #expect(wired.hasSuffix("Wired OPENAI_API_KEY into profile main.\n> Use it: rv run --secret OPENAI_API_KEY -- <command>\n"))
    }

    @Test func setRerunAfterAFailedStoreStoresTheValueUnderTheSameEnvironmentDefinition() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        func setToken(_ environment: SecretsEnvironment) -> Result<String, CommandFailure> {
            SecretsRun.set(
                name: "GH_TOKEN", value: Data("ghp-12345678".utf8), definition: .environment, agents: [],
                description: nil, environment: environment)
        }
        #expect((try? setToken(refusingStore(fixture)).get()) == nil)
        let defined = try Data(contentsOf: fixture.secretsFile)

        let text = try setToken(fixture.environment()).get()
        #expect(text.hasPrefix(
            "✓ Stored GH_TOKEN in \(SecretKeychain.storeName) (rv.secrets).\n"
                + "  Delivery: environment (real value in the cage), weaker than a stand-in.\n"))
        #expect(fixture.keychain.items.withLock { $0["rv.secrets/GH_TOKEN"] } == Data("ghp-12345678".utf8))
        #expect(try Data(contentsOf: fixture.secretsFile) == defined)
    }

    /// A re-run whose flags differ from the definition on file is refused as
    /// before: set never changes an existing secret's delivery, agents or
    /// description. The refusal names the form that does store a value.
    @Test func setRerunWithDifferentFlagsIsRefusedAndNamesWhatWorks() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        func acme(
            _ upstream: String = "https://api.acme.example", baseURLEnv: String = "ACME_URL",
            binaries: [String]? = nil
        ) -> SecretsRun.Definition {
            .gateway(upstream: upstream, baseURLEnv: baseURLEnv, placeholderPrefix: "", binaries: binaries)
        }
        _ = SecretsRun.set(
            name: "ACME_KEY", value: Data("acme-12345678".utf8), definition: acme(), agents: ["codex"],
            description: "acme calls", environment: refusingStore(fixture))
        let defined = try Data(contentsOf: fixture.secretsFile)
        let refusal = Self.alreadyDefined("ACME_KEY")
        let reruns: [(definition: SecretsRun.Definition, agents: [String], description: String?)] = [
            (acme("https://other.example"), ["codex"], "acme calls"),
            (acme(baseURLEnv: "OTHER_URL"), ["codex"], "acme calls"),
            (acme(binaries: ["/usr/bin/curl"]), ["codex"], "acme calls"),
            (SecretsRun.Definition.environment, ["codex"], "acme calls"),
            (acme(), ["claude"], "acme calls"),
            (acme(), [], "acme calls"),
            (acme(), ["codex"], "other calls"),
            (acme(), ["codex"], nil),
        ]
        for rerun in reruns {
            #expect(SecretsRun.set(
                name: "ACME_KEY", value: Data("acme-12345678".utf8), definition: rerun.definition,
                agents: rerun.agents, description: rerun.description, environment: fixture.environment())
                == .failure(refusal))
        }
        #expect(fixture.keychain.items.withLock { $0.isEmpty })
        #expect(try Data(contentsOf: fixture.secretsFile) == defined)
    }

    @Test func setWhoseValueCannotBeStoredSaysTheDefinitionWasSavedAndHowToRetry() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        guard case .failure(let failure) = SecretsRun.set(
            name: "ACME_KEY", value: Data("acme-12345678".utf8),
            definition: .gateway(upstream: "https://api.acme.example", baseURLEnv: "ACME_URL", placeholderPrefix: ""),
            agents: [], description: nil, environment: refusingStore(fixture))
        else {
            Issue.record("a value that could not be stored was reported stored")
            return
        }
        #expect(failure.message
            == "could not store ACME_KEY \(SecretKeychainWriter.storeFailureSuffix); its definition was saved to "
                + "secrets.json, but the value you gave was not stored: once \(SecretKeychain.storeName) is available, run this "
                + "command again or `rv secrets add ACME_KEY` to store it")
    }

    /// Allow rules, surfaces, the placeholder prefix and the order of agents
    /// are all part of the definition: a re-run that differs in any is refused.
    @Test func setRerunDifferingInScopePrefixOrAgentOrderIsRefused() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let readOnly = try SecretsRun.allowances(["read-only"]).get()
        let posts = try SecretsRun.allowances(["POST /v1/**"]).get()
        func acme(
            prefix: String = "acme-", surfaces: Set<GatewaySurface> = [.header], allow: [GatewayAllowance]
        ) -> SecretsRun.Definition {
            .gateway(
                upstream: "https://api.acme.example", baseURLEnv: "ACME_URL", placeholderPrefix: prefix,
                surfaces: surfaces, allow: allow)
        }
        _ = SecretsRun.set(
            name: "ACME_KEY", value: Data("acme-12345678".utf8), definition: acme(allow: readOnly),
            agents: ["codex", "claude"], description: nil, environment: refusingStore(fixture))
        let defined = try Data(contentsOf: fixture.secretsFile)
        let reruns: [(definition: SecretsRun.Definition, agents: [String])] = [
            (acme(allow: posts), ["codex", "claude"]),
            (acme(allow: []), ["codex", "claude"]),
            (acme(surfaces: [.header, .query], allow: readOnly), ["codex", "claude"]),
            (acme(prefix: "", allow: readOnly), ["codex", "claude"]),
            (acme(prefix: "other-", allow: readOnly), ["codex", "claude"]),
            (acme(allow: readOnly), ["claude", "codex"]),
        ]
        for rerun in reruns {
            #expect(SecretsRun.set(
                name: "ACME_KEY", value: Data("acme-12345678".utf8), definition: rerun.definition,
                agents: rerun.agents, description: nil, environment: fixture.environment())
                == .failure(Self.alreadyDefined("ACME_KEY")))
        }
        #expect(fixture.keychain.items.withLock { $0.isEmpty })
        #expect(try Data(contentsOf: fixture.secretsFile) == defined)
        // The command as first run is still accepted.
        _ = try SecretsRun.set(
            name: "ACME_KEY", value: Data("acme-12345678".utf8), definition: acme(allow: readOnly),
            agents: ["codex", "claude"], description: nil, environment: fixture.environment()).get()
        #expect(fixture.keychain.items.withLock { $0["rv.secrets/ACME_KEY"] } == Data("acme-12345678".utf8))
        #expect(try Data(contentsOf: fixture.secretsFile) == defined)
    }

    /// The upstream is compared as secrets.json stores it: host case and a
    /// trailing slash are normalised away, an explicit port is not.
    @Test func setRerunComparesTheUpstreamAsSecretsJsonStoresIt() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        func setAcme(_ upstream: String, _ environment: SecretsEnvironment) -> Result<String, CommandFailure> {
            SecretsRun.set(
                name: "ACME_KEY", value: Data("acme-12345678".utf8),
                definition: .gateway(upstream: upstream, baseURLEnv: "ACME_URL", placeholderPrefix: ""),
                agents: [], description: nil, environment: environment)
        }
        _ = setAcme("https://api.acme.example/v1", refusingStore(fixture))
        let defined = try Data(contentsOf: fixture.secretsFile)
        #expect(setAcme("https://api.acme.example:443/v1", fixture.environment())
            == .failure(Self.alreadyDefined("ACME_KEY")))
        #expect(fixture.keychain.items.withLock { $0.isEmpty })
        _ = try setAcme("https://API.Acme.example/v1/", fixture.environment()).get()
        #expect(fixture.keychain.items.withLock { $0["rv.secrets/ACME_KEY"] } == Data("acme-12345678".utf8))
        #expect(try Data(contentsOf: fixture.secretsFile) == defined)
    }

    /// A rule added to secrets.json by hand is part of the definition: the
    /// command that first defined the secret no longer matches it.
    @Test func setRerunOfADefinitionWithAHandAddedApproveRuleIsRefused() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let definition = SecretsRun.Definition.gateway(
            upstream: "https://api.acme.example", baseURLEnv: "ACME_URL", placeholderPrefix: "")
        _ = SecretsRun.set(
            name: "ACME_KEY", value: Data("acme-12345678".utf8), definition: definition, agents: [],
            description: nil, environment: refusingStore(fixture))
        var configuration = try SecretsRun.configuration(fixture.environment()).get()
        let index = try #require(configuration.secrets.firstIndex(where: { $0.name == "ACME_KEY" }))
        guard case .gateway(var binding) = configuration.secrets[index].delivery else {
            Issue.record("expected gateway delivery")
            return
        }
        binding.approve = try SecretsRun.allowances(["POST /v1/**"]).get()
        configuration.secrets[index].delivery = .gateway(binding)
        _ = try configuration.write(configDirectory: fixture.directory).get()
        let edited = try Data(contentsOf: fixture.secretsFile)

        #expect(SecretsRun.set(
            name: "ACME_KEY", value: Data("acme-12345678".utf8), definition: definition, agents: [],
            description: nil, environment: fixture.environment())
            == .failure(Self.alreadyDefined("ACME_KEY")))
        #expect(fixture.keychain.items.withLock { $0.isEmpty })
        #expect(try Data(contentsOf: fixture.secretsFile) == edited)
        // The bare form still stores the value.
        _ = try SecretsRun.set(
            name: "ACME_KEY", value: Data("acme-12345678".utf8), definition: nil, agents: [], description: nil,
            environment: fixture.environment()).get()
        #expect(fixture.keychain.items.withLock { $0["rv.secrets/ACME_KEY"] } == Data("acme-12345678".utf8))
    }

    /// A matching re-run with a new expiry writes secrets.json once and
    /// records exactly what the bare form records for the same change.
    @Test func setRerunWithANewExpiryRecordsWhatTheBareFormRecords() throws {
        let now = try #require(SecretExpiry.parse("2026-11-01T12:00:00Z"))
        let december = try #require(SecretExpiry.parse("2026-12-31"))
        let january = try #require(SecretExpiry.parse("2027-01-31"))
        let definition = SecretsRun.Definition.gateway(
            upstream: "https://api.acme.example", baseURLEnv: "ACME_URL", placeholderPrefix: "")
        func outcome(rerunWith rerun: SecretsRun.Definition?) throws -> (file: Data, events: [AuditEvent]) {
            let fixture = try SecretsCLIFixture()
            defer { fixture.tearDown() }
            _ = SecretsRun.set(
                name: "ACME_KEY", value: Data("acme-12345678".utf8), definition: definition, agents: [],
                description: nil, environment: refusingStore(fixture), expires: .some(december), now: now)
            _ = try SecretsRun.set(
                name: "ACME_KEY", value: Data("acme-12345678".utf8), definition: rerun, agents: [],
                description: nil, environment: fixture.environment(), expires: .some(january), now: now).get()
            #expect(fixture.keychain.items.withLock { $0["rv.secrets/ACME_KEY"] } == Data("acme-12345678".utf8))
            #expect(try SecretsRun.configuration(fixture.environment()).get().secret(named: "ACME_KEY")?.expires
                == january)
            let events = AuditLedger(configDirectory: fixture.directory).events(AuditFilter(kinds: ["config.changed"]))
            return (try Data(contentsOf: fixture.secretsFile), events)
        }
        let rerun = try outcome(rerunWith: definition)
        let bare = try outcome(rerunWith: nil)
        #expect(rerun.file == bare.file)
        #expect(rerun.events.count == 3)
        #expect(rerun.events.map(\.subject) == bare.events.map(\.subject))
        #expect(rerun.events.map(\.detail) == bare.events.map(\.detail))
    }

    /// An accepted re-run still meets organization policy before the value is stored.
    @Test func setRerunStopsAtOrganizationPolicyBeforeStoringTheValue() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        _ = SecretsRun.set(
            name: "GH_TOKEN", value: Data("ghp-12345678".utf8), definition: .environment, agents: [],
            description: nil, environment: refusingStore(fixture))
        let defined = try Data(contentsOf: fixture.secretsFile)
        var environment = fixture.environment()
        environment.managed = .active(ManagedPolicyBundle(
            policy: try ManagedPolicy.decode(Data(#"{"version":1,"secrets":{"allowEnvironmentDelivery":false}}"#.utf8)).get(),
            sha256: "abc", isSigned: true, directory: "/managed"))
        guard case .failure(let failure) = SecretsRun.set(
            name: "GH_TOKEN", value: Data("ghp-12345678".utf8), definition: .environment, agents: [],
            description: nil, environment: environment)
        else {
            Issue.record("a re-run that organization policy forbids stored its value")
            return
        }
        #expect(failure.message.hasPrefix("organization policy: "))
        #expect(fixture.keychain.items.withLock { $0.isEmpty })
        #expect(try Data(contentsOf: fixture.secretsFile) == defined)
    }

    /// Removing a definition only removes access, so it goes through (and
    /// the value goes) while the audit log is unwritable.
    @Test func removeWhenTheChangeCannotBeRecordedStillRemoves() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        _ = try SecretsRun.set(
            name: "GH_TOKEN", value: Data("ghp-12345678".utf8), definition: .environment, agents: [],
            description: nil, environment: environment).get()
        let log = fixture.directory.appendingPathComponent("audit.jsonl")
        try FileManager.default.removeItem(at: log)
        try FileManager.default.createDirectory(at: log, withIntermediateDirectories: true)
        let text = try SecretsRun.remove(name: "GH_TOKEN", environment: environment).get()
        #expect(text.contains("Removed GH_TOKEN from secrets.json."))
        #expect(fixture.keychain.items.withLock { $0.isEmpty })
        #expect(try SecretsRun.configuration(environment).get().secrets.isEmpty)
    }

    @Test func removeDeletesTheDefinitionAndTheStoredValue() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        _ = SecretsRun.set(
            name: "GH_TOKEN", value: Data("ghp-12345678".utf8), definition: .environment, agents: [],
            description: nil, environment: environment)
        try fixture.writeProfiles(#"{"version":1,"profiles":[{"id":"ci","projects":["/tmp"],"executableLinks":[],"readFiles":[],"readTrees":[],"writeTrees":[],"credentials":[],"environment":[],"secrets":["GH_TOKEN"]}]}"#)
        let text = try SecretsRun.remove(name: "GH_TOKEN", environment: environment).get()
        #expect(text == """
            Deleted GH_TOKEN from \(SecretKeychain.storeName) (rv.secrets).
            Removed GH_TOKEN from secrets.json.
            warning: profiles ci still list GH_TOKEN; their launches will fail until you remove it.

            """)
        #expect(fixture.keychain.items.withLock { $0.isEmpty })
        #expect(try SecretsRun.configuration(environment).get().secrets.isEmpty)
    }

    @Test func scanReportsFileAndLineButNeverTheValue() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        _ = SecretsRun.set(
            name: "GH_TOKEN", value: Data("ghp-leaky-12345678".utf8), definition: .environment, agents: [],
            description: nil, environment: environment)
        let tree = fixture.directory.appendingPathComponent("tree", isDirectory: true)
        try FileManager.default.createDirectory(
            at: tree.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        try Data("line one\nexport GH=ghp-leaky-12345678\n".utf8).write(to: tree.appendingPathComponent(".env"))
        try Data("ghp-leaky-12345678".utf8).write(to: tree.appendingPathComponent(".git/config"))
        try Data("clean".utf8).write(to: tree.appendingPathComponent("README"))
        let report = try SecretsRun.scan(
            root: tree, configuration: try SecretsRun.configuration(environment).get(), environment: environment).get()
        #expect(report.findings == [SecretLeakFinding(path: ".env", line: 2, secret: "GH_TOKEN")])
    }

    @Test func describeAndVarlockImportNeverCarryAValue() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let schema = fixture.directory.appendingPathComponent("app.env.schema")
        let literal = "sk-live-abcdefghijklmnopqrstuvwxyz"
        try Data("""
            # @defaultSensitive=false
            # ---
            # OpenAI
            # @sensitive @type=string(startsWith=sk-)
            OPENAI_API_KEY=op(op://Eng/OpenAI/credential)
            # @sensitive
            LITERAL=\(literal)
            PORT=3000
            """.utf8).write(to: schema)
        let imported = try SecretsRun.importVarlock(path: schema, dryRun: true, environment: fixture.environment()).get()
        #expect(imported.contains(
            "import OPENAI_API_KEY: provider onePassword, delivery environment (real value in the cage), "
                + "type string(startsWith=sk-)"))
        #expect(imported.contains("dry run: nothing written"))
        #expect(imported.contains(literal) == false)
        #expect(FileManager.default.fileExists(atPath: fixture.secretsFile.path) == false)
        _ = try SecretsRun.importVarlock(path: schema, dryRun: false, environment: fixture.environment()).get()
        let stored = try String(contentsOf: fixture.secretsFile, encoding: .utf8)
        #expect(stored.contains(literal) == false)
        #expect(stored.contains("op://Eng/OpenAI/credential"))
        let again = try SecretsRun.importVarlock(path: schema, dryRun: false, environment: fixture.environment()).get()
        #expect(again.contains("already defines it"))
        let report = SecretsRun.describe(try SecretsRun.configuration(fixture.environment()).get())
        #expect(report.secrets == [
            SecretsRun.DescribeRow(
                name: "OPENAI_API_KEY", description: "OpenAI", type: "string(startsWith=sk-)",
                delivery: "environment", source: "onePassword"),
        ])
        let text = SecretsRun.describeText(report)
        #expect(text.contains("op://") == false)
        #expect(text.contains("OPENAI_API_KEY  onePassword  environment"))
        let json = try RobotJSON.encode(report, options: .pretty)
        #expect(json.contains("\"source\" : \"onePassword\"") || json.contains("\"source\": \"onePassword\""))
    }

    /// rv sends a Vault token to a schema's `@initHcpVault` url, so the import names it.
    @Test func varlockImportNamesASchemaVaultServer() {
        let pinned = SecretDefinition(
            name: "DB_PASS",
            source: .vault(path: "kv/data/db", field: "DB_PASS", address: URL(string: "https://vault.example.com:8200")),
            delivery: .environment)
        #expect(SecretsRun.importLine(pinned).hasSuffix(", Vault server vault.example.com:8200"))
        let ambient = SecretDefinition(
            name: "DB_PASS", source: .vault(path: "kv/data/db", field: "DB_PASS", address: nil), delivery: .environment)
        #expect(SecretsRun.importLine(ambient).contains("Vault server") == false)
    }

    @Test func varlockProxyImportsAsGatewayDelivery() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let schema = fixture.directory.appendingPathComponent("app.env.schema")
        try Data("""
            # @proxy(domain=api.example.com) @type=string(startsWith=ak_)
            ACME_KEY=op(op://Eng/Acme/key)
            """.utf8).write(to: schema)
        let text = try SecretsRun.importVarlock(path: schema, dryRun: false, environment: fixture.environment()).get()
        #expect(text.contains("import ACME_KEY: provider onePassword, delivery gateway → api.example.com via $ACME_KEY_BASE_URL"))
        #expect(text.contains("wrote secrets.json (1 secret)\n"))
        let stored = try #require(try SecretsRun.configuration(fixture.environment()).get().secret(named: "ACME_KEY"))
        #expect(stored.delivery == .gateway(SecretGatewayBinding(
            upstream: URL(string: "https://api.example.com")!, baseURLEnv: "ACME_KEY_BASE_URL", placeholderPrefix: "ak_")))
    }

    @Test func varlockImportSkipsASecretWhoseVariableSecretsJsonAlreadySets() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let schema = fixture.directory.appendingPathComponent("app.env.schema")
        try Data("""
            # @proxy(domain=api.acme.com)
            ACME_KEY=op(op://Eng/Acme/key)
            OTHER=op(op://Eng/Other/key)
            """.utf8).write(to: schema)
        try SecretsConfiguration(secrets: [
            SecretDefinition(name: "ACME_KEY_BASE_URL", source: .onePassword(reference: "op://Eng/Url/value"), delivery: .environment),
        ]).write(configDirectory: fixture.directory).get()
        let text = try SecretsRun.importVarlock(path: schema, dryRun: false, environment: fixture.environment()).get()
        #expect(text.contains("skip ACME_KEY: secrets.json or another imported secret already sets $ACME_KEY_BASE_URL"))
        #expect(text.contains("wrote secrets.json (1 secret)\n"))
        let stored = try SecretsRun.configuration(fixture.environment()).get()
        #expect(stored.secret(named: "OTHER") != nil)
        #expect(stored.secret(named: "ACME_KEY") == nil)
    }

    @Test func varlockImportSkipsOneOfTwoImportedSecretsSettingTheSameVariable() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let schema = fixture.directory.appendingPathComponent("app.env.schema")
        try Data("""
            # @proxy(domain=api.example.com)
            ACME=op(op://Eng/Acme/key)
            # @sensitive
            ACME_BASE_URL=op(op://Eng/Acme/url)
            """.utf8).write(to: schema)
        let text = try SecretsRun.importVarlock(path: schema, dryRun: false, environment: fixture.environment()).get()
        #expect(text.contains("skip ACME_BASE_URL: secrets.json or another imported secret already sets $ACME_BASE_URL"))
        #expect(try SecretsRun.configuration(fixture.environment()).get().secrets.map(\.name) == ["ACME"])
    }

    @Test func varlockImportDoesNotBlameAnAlreadyDefinedSecretForAVariableItNoLongerSets() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let schema = fixture.directory.appendingPathComponent("app.env.schema")
        try Data("""
            # @proxy(domain=api.example.com)
            ACME=op(op://Eng/Acme/key)
            # @sensitive
            ACME_BASE_URL=op(op://Eng/Acme/url)
            """.utf8).write(to: schema)
        try SecretsConfiguration(secrets: [
            SecretDefinition(name: "ACME", source: .onePassword(reference: "op://Eng/Acme/key"), delivery: .environment),
        ]).write(configDirectory: fixture.directory).get()
        let text = try SecretsRun.importVarlock(path: schema, dryRun: false, environment: fixture.environment()).get()
        #expect(text.contains("skip ACME: secrets.json already defines it"))
        #expect(try SecretsRun.configuration(fixture.environment()).get().secret(named: "ACME_BASE_URL") != nil)
    }

    @Test func varlockImportWiresEveryNameIntoAnExistingProfile() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let schema = fixture.directory.appendingPathComponent("app.env.schema")
        try Data("""
            NEW_KEY=op(op://Eng/New/credential)
            OLD_KEY=op(op://Eng/Old/credential)
            """.utf8).write(to: schema)
        try SecretsConfiguration(secrets: [
            SecretDefinition(name: "OLD_KEY", source: .onePassword(reference: "op://Eng/Old/credential"), delivery: .environment),
        ]).write(configDirectory: fixture.directory).get()
        let missing = SecretsRun.importVarlock(
            path: schema, dryRun: false, profile: "main", environment: fixture.environment())
        #expect(missing.failureMessage?.contains("profile main does not exist") == true)
        #expect(try SecretsRun.configuration(fixture.environment()).get().secret(named: "NEW_KEY") == nil)
        try fixture.writeProfiles(#"{"version":1,"profiles":[{"id":"main","projects":["/tmp"],"executableLinks":[],"readFiles":[],"readTrees":[],"writeTrees":[],"credentials":[],"environment":[],"secrets":[]}]}"#)
        let text = try SecretsRun.importVarlock(
            path: schema, dryRun: false, profile: "main", environment: fixture.environment()).get()
        #expect(text.contains("wired NEW_KEY, OLD_KEY into profile main"))
        #expect(SecretsRun.profiles(fixture.environment()).first?.secrets == ["NEW_KEY", "OLD_KEY"])
    }

    @Test func hookInstallKeepsTheExistingHookAndScansTheIndex() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let work = fixture.directory.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try git(work, ["init", "-q"])
        let foreign = work.appendingPathComponent(".git/hooks/pre-commit")
        let original = "#!/bin/sh\necho foreign\n"
        try Data(original.utf8).write(to: foreign)
        chmod(foreign.path, 0o755)
        let installed = try SecretGitHook.install(workTree: work, rvPath: "/usr/bin/true").get()
        #expect(installed.contains("installed"))
        let hook = try String(contentsOf: foreign, encoding: .utf8)
        #expect(hook.hasPrefix("#!/bin/sh\n# >>> rv secrets >>>\n"))
        #expect(hook.contains("[ -x '/usr/bin/true' ]"))
        #expect(hook.hasSuffix("# <<< rv secrets <<<\necho foreign\n"))
        #expect(FileManager.default.fileExists(atPath: work.appendingPathComponent(".git/hooks/pre-commit.rv-saved").path) == false)
        _ = try SecretGitHook.install(workTree: work, rvPath: "/opt/rv/bin/rv").get()
        let reinstalled = try String(contentsOf: foreign, encoding: .utf8)
        #expect(reinstalled.components(separatedBy: SecretGitHook.beginMarker).count == 2)
        #expect(reinstalled.contains("[ -x '/opt/rv/bin/rv' ]"))
        #expect(reinstalled.contains("/usr/bin/true") == false)

        let value = "hook-secret-value-xyz"
        let configuration = SecretsConfiguration(secrets: [
            SecretDefinition(name: "GH_TOKEN", source: .hostEnvironment(variable: "GH_TOKEN"), delivery: .environment),
        ])
        _ = try configuration.write(configDirectory: fixture.directory).get()
        let environment = fixture.environment(host: ["GH_TOKEN": value])
        try Data("clean\n".utf8).write(to: work.appendingPathComponent("clean.txt"))
        try Data("\(value)\n".utf8).write(to: work.appendingPathComponent("leak.txt"))
        try git(work, ["add", "clean.txt"])
        let clean = try SecretsRun.hookRun(workTree: work, environment: environment).get()
        #expect(clean.failed == false)
        #expect(clean.text.contains(value) == false)
        try git(work, ["add", "leak.txt"])
        // The index is scanned, not the worktree: cleaning the file on disk does not hide the staged leak.
        try Data("clean now\n".utf8).write(to: work.appendingPathComponent("leak.txt"))
        let leaked = try SecretsRun.hookRun(workTree: work, environment: environment).get()
        #expect(leaked.failed)
        // One glyph line per finding, then the fix, never the off switch:
        // whoever commits may be an agent.
        #expect(leaked.text == "✕ leak.txt:1  GH_TOKEN\n> use it: rv run --secret GH_TOKEN -- <command>\n")
        #expect(leaked.text.contains("rv.secretsScan") == false)
        #expect(leaked.text.contains("rv-secrets:allow") == false)
        #expect(leaked.text.contains(value) == false)

        let removed = try SecretGitHook.uninstall(workTree: work).get()
        #expect(removed.contains("removed rv's block"))
        #expect(try String(contentsOf: foreign, encoding: .utf8) == original)
    }

    @Test func hookPaintsOnlyTheGlyphsAndOnlyWithAColorPalette() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let work = fixture.directory.appendingPathComponent("repo-color")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try git(work, ["init", "-q"])
        let token = "AK" + "IA" + "Q3MZ7XK2LP5VN4RT"
        try Data("key: \(token)\n".utf8).write(to: work.appendingPathComponent("leak.txt"))
        try git(work, ["add", "leak.txt"])
        let color = Palette(for: ColorCapability(colorsEnabled: true))
        let painted = try SecretsRun.hookRun(workTree: work, environment: fixture.environment(), palette: color).get()
        #expect(painted.failed)
        // Red ✕ and a grey >, the next step's mark; the rest of each line stays plain.
        #expect(painted.text == color.deny + "✕" + color.reset + " leak.txt:1  aws-access-key-id\n"
            + color.silver + ">" + color.reset + " move it: rv secrets add AWS_ACCESS_KEY_ID\n")
        let plain = try SecretsRun.hookRun(workTree: work, environment: fixture.environment()).get()
        #expect(plain.text == "✕ leak.txt:1  aws-access-key-id\n> move it: rv secrets add AWS_ACCESS_KEY_ID\n")
    }

    @Test func hookFindsPatternsPastTheFirstMebibyteAndReportsOversizedFiles() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let work = fixture.directory.appendingPathComponent("repo-large")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try git(work, ["init", "-q"])
        let token = "AK" + "IA" + "Q3MZ7XK2LP5VN4RT"
        let padding = String(repeating: "filler line\n", count: 120_000)
        try Data((padding + "key: \(token)\n").utf8).write(to: work.appendingPathComponent("big.txt"))
        let huge = work.appendingPathComponent("huge.bin")
        #expect(FileManager.default.createFile(atPath: huge.path, contents: nil))
        let handle = try FileHandle(forWritingTo: huge)
        try handle.truncate(atOffset: UInt64(SecretLeakScanner.maximumFileBytes + 1))
        try handle.close()
        try git(work, ["add", "big.txt", "huge.bin"])
        let result = try SecretsRun.hookRun(workTree: work, environment: fixture.environment()).get()
        #expect(result.failed)
        #expect(result.text.contains("✕ big.txt:120001  aws-access-key-id\n"))
        #expect(result.text.hasSuffix("> move it: rv secrets add AWS_ACCESS_KEY_ID\n"))
        #expect(result.text.contains("not scanned (over 8 MiB): huge.bin"))
        #expect(result.text.contains(token) == false)

        try git(work, ["rm", "-q", "--cached", "big.txt"])
        let oversizedOnly = try SecretsRun.hookRun(workTree: work, environment: fixture.environment()).get()
        #expect(oversizedOnly.failed == false)
        #expect(oversizedOnly.text.contains("not scanned (over 8 MiB): huge.bin"))
        #expect(oversizedOnly.text.contains("No secrets in the staged files that were scanned."))
        #expect(oversizedOnly.text.contains("warning: 1 file not scanned; the commit is not blocked for these"))
    }

    @Test func hookKillSwitchSkipsTheScanWithANotice() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let work = fixture.directory.appendingPathComponent("repo-kill")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try git(work, ["init", "-q"])
        let finding = fixture.directory.appendingPathComponent("rv-finds")
        try writeExecutableScript(at: finding, source: "#!/bin/sh\necho finding\nexit 1\n")
        _ = try SecretGitHook.install(workTree: work, rvPath: finding.path).get()
        func runHook() throws -> (status: Int32, stderr: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [work.appendingPathComponent(".git/hooks/pre-commit").path]
            process.currentDirectoryURL = work
            // No rv on PATH: the block falls back to the recorded stand-in.
            process.environment = ["PATH": "/usr/bin:/bin", "HOME": fixture.directory.path]
            let err = Pipe()
            process.standardError = err
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            let stderr = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return (process.terminationStatus, stderr)
        }
        #expect(try runHook().status == 1)
        try git(work, ["config", "rv.secretsScan", "false"])
        let skipped = try runHook()
        #expect(skipped.status == 0)
        #expect(skipped.stderr.contains("skipped its staged-content scan"))
    }

    @Test func scanAndHookRunRefuseWhatOrganizationPolicyForbidsWithoutResolvingIt() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let work = fixture.directory.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try git(work, ["init", "-q"])
        let configuration = SecretsConfiguration(secrets: [
            SecretDefinition(name: "HOST_TOKEN", source: .hostEnvironment(variable: "HOST_TOKEN"), delivery: .environment)
        ])
        _ = try configuration.write(configDirectory: fixture.directory).get()
        let resolved = Mutex(0)
        var environment = fixture.environment()
        environment.resolver = SecretResolver { _ in
            resolved.withLock { $0 += 1 }
            return .success(SecretValue("policy-value-12345678")!)
        }
        environment.managed = .active(ManagedPolicyBundle(
            policy: try ManagedPolicy.decode(Data(#"{"version":1,"secrets":{"allowedSources":["keychain"]}}"#.utf8)).get(),
            sha256: "abc", isSigned: true, directory: "/managed"))
        let reason = "organization policy: HOST_TOKEN uses a hostEnvironment source, which is not allowed"

        let report = try SecretsRun.scan(root: work, configuration: configuration, environment: environment).get()
        #expect(report.skipped == ["HOST_TOKEN: \(reason)"])
        let hook = try SecretsRun.hookRun(workTree: work, environment: environment).get()
        #expect(hook.text.contains("could not check HOST_TOKEN: \(reason)"))
        #expect(hook.text.contains("warning: 1 secret not checked; the commit is not blocked for these"))
        #expect(resolved.withLock { $0 } == 0, "a disallowed source must not be resolved")

        environment.managed = .invalid("policy.json.sig does not verify")
        let invalid = "organization policy is invalid: policy.json.sig does not verify"
        guard case .failure(let scanFailure) = SecretsRun.scan(root: work, configuration: configuration, environment: environment),
            case .failure(let hookFailure) = SecretsRun.hookRun(workTree: work, environment: environment)
        else {
            Issue.record("an invalid organization policy must fail scan and hook run")
            return
        }
        #expect(scanFailure.message == invalid)
        #expect(hookFailure.message == invalid)
        #expect(resolved.withLock { $0 } == 0)
    }

    /// AC-006: scan, the `rv secrets scan` pipeline and the hook run print the
    /// same bytes for every outcome a host-side read can have: a value found,
    /// an OAuth secret whose client secret is unreadable, an AWS profile with
    /// unusable credentials, a source the organization forbids, and a missing value.
    @Test func scanOutputIsGoldenForEveryReadOutcome() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let work = fixture.directory.appendingPathComponent("repo-golden")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try git(work, ["init", "-q"])
        let plain = "plain-leak-value-1234567"
        let refreshToken = "rt-leaked-0000111122223333"
        try Data("a=\(plain)\nb=\(refreshToken)\n".utf8).write(to: work.appendingPathComponent("leak.txt"))
        try git(work, ["add", "leak.txt"])
        let oauth = OAuthSource(
            tokenURL: URL(string: "https://issuer.example.com/token")!, clientID: "client-1",
            clientSecret: SecretKeychainItem(service: "rv.oauth", account: "cs"),
            refreshToken: SecretKeychainItem(service: "rv.oauth", account: "rt"))
        let aws = AWSSigningBinding(
            upstream: URL(string: "https://s3.us-east-1.amazonaws.com")!, region: "us-east-1", service: "s3",
            endpointEnv: "AWS_ENDPOINT_URL_S3", allow: [.preset(.readOnly)])
        let configuration = SecretsConfiguration(secrets: [
            SecretDefinition(name: "PLAIN", source: .hostEnvironment(variable: "PLAIN"), delivery: .environment),
            SecretDefinition(name: "GH", source: .oauth(oauth), delivery: .gateway(SecretGatewayBinding(
                upstream: URL(string: "https://api.example.com")!, baseURLEnv: "GH_API"))),
            SecretDefinition(name: "AWS_DEV", source: .awsProfile(profile: "dev"), delivery: .awsSigV4(aws)),
            SecretDefinition(name: "OP_KEY", source: .onePassword(reference: "op://Prod/Op/key"), delivery: .environment),
            SecretDefinition(name: "MISSING", source: .hostEnvironment(variable: "MISSING"), delivery: .environment),
        ])
        _ = try configuration.write(configDirectory: fixture.directory).get()
        let reads = Mutex<[SecretSource]>([])
        var environment = fixture.environment()
        environment.resolver = SecretResolver { source in
            reads.withLock { $0.append(source) }
            switch source {
            case .hostEnvironment("PLAIN"): return .success(SecretValue(plain)!)
            case .keychain(_, "rt"): return .success(SecretValue(refreshToken)!)
            case .awsProfile: return .success(SecretValue("not credentials")!)
            default: return .failure(.notFound(source.locator))
            }
        }
        environment.managed = .active(ManagedPolicyBundle(
            policy: try ManagedPolicy.decode(Data(
                #"{"version":1,"secrets":{"allowedSources":["keychain","hostEnvironment","awsProfile","oauth"]}}"#.utf8)).get(),
            sha256: "abc", isSigned: true, directory: "/managed"))

        _ = try SecretsRun.scan(root: work, configuration: configuration, environment: environment).get()
        // `rv secrets scan` with no path, as `SecretsScanTargets.run` composes it.
        let targets = try SecretsScanTargets.resolve([], directory: work.path).get()
        let values = try SecretsRun.scannableValues(configuration, environment: environment, skippedPrefix: "").get()
        let scanned = try SecretsScanTargets.scan(
            targets, values: values.values, skipped: values.skipped, directory: work.path).get()
        #expect(SecretsScanTargets.text(scanned, defined: Set(configuration.secrets.map(\.name))) == """
            ✕ leak.txt:1   PLAIN
            ✕ leak.txt:2   GH
              could not check GH: not found: keychain rv.oauth/cs
              could not check AWS_DEV: the AWS profile did not return usable credentials
              could not check OP_KEY: organization policy: OP_KEY uses a onePassword source, which is not allowed
              could not check MISSING: not found: host $MISSING
            > rv run --secret PLAIN -- <command>   uses them without the file

            """)
        #expect(try RobotJSON.encode(scanned, options: .pretty) == #"""
            {
              "findings" : [
                {
                  "line" : 1,
                  "path" : "leak.txt",
                  "secret" : "PLAIN"
                },
                {
                  "line" : 2,
                  "path" : "leak.txt",
                  "secret" : "GH"
                }
              ],
              "skipped" : [
                "GH: not found: keychain rv.oauth/cs",
                "AWS_DEV: the AWS profile did not return usable credentials",
                "OP_KEY: organization policy: OP_KEY uses a onePassword source, which is not allowed",
                "MISSING: not found: host $MISSING"
              ],
              "tooLarge" : [

              ]
            }

            """#)

        let hook = try SecretsRun.hookRun(workTree: work, environment: environment).get()
        #expect(hook.failed)
        #expect(hook.text == """
            ✕ leak.txt:1  PLAIN
            ✕ leak.txt:2  GH
            could not check GH: not found: keychain rv.oauth/cs
            could not check AWS_DEV: the AWS profile did not return usable credentials
            could not check OP_KEY: organization policy: OP_KEY uses a onePassword source, which is not allowed
            could not check MISSING: not found: host $MISSING
            warning: 4 secrets not checked; the commit is not blocked for these
            > use it: rv run --secret PLAIN -- <command>
            > use it: rv run --secret GH -- <command>

            """)
        #expect(reads.withLock { $0 }.contains { $0.kind == .onePassword } == false, "a forbidden source is never read")
        #expect(reads.withLock { $0 }.contains { $0.kind == .oauth } == false, "a scan never mints")
    }

    /// An invalid organization policy fails the whole scan and hook run, even
    /// with no secrets defined, and reads nothing.
    @Test func scanAndHookRunFailOnAnInvalidPolicyWithNoSecrets() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let work = fixture.directory.appendingPathComponent("repo-empty")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try git(work, ["init", "-q"])
        let configuration = SecretsConfiguration(secrets: [])
        _ = try configuration.write(configDirectory: fixture.directory).get()
        let resolved = Mutex(0)
        var environment = fixture.environment()
        environment.resolver = SecretResolver { _ in
            resolved.withLock { $0 += 1 }
            return .success(SecretValue("value-12345678")!)
        }
        environment.managed = .invalid("policy.json.sig does not verify")
        let invalid = "organization policy is invalid: policy.json.sig does not verify"
        guard case .failure(let values) = SecretsRun.scannableValues(
            configuration, environment: environment, skippedPrefix: ""),
            case .failure(let scan) = SecretsRun.scan(root: work, configuration: configuration, environment: environment),
            case .failure(let hook) = SecretsRun.hookRun(workTree: work, environment: environment)
        else {
            Issue.record("an invalid organization policy must fail the scan even with no secrets")
            return
        }
        #expect(values.message == invalid)
        #expect(scan.message == invalid)
        #expect(hook.message == invalid)
        #expect(resolved.withLock { $0 } == 0)
    }

    @Test func awsProfilesAreCheckedScannedAndDescribedAsCredentialSets() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let work = fixture.directory.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try git(work, ["init", "-q"])
        let realSecret = "awsSecretKeyForScan/0000+1111"
        try Data("aws_secret_access_key = \(realSecret)\n".utf8).write(to: work.appendingPathComponent("creds.ini"))
        let binding = AWSSigningBinding(
            upstream: URL(string: "https://s3.us-east-1.amazonaws.com")!, region: "us-east-1", service: "s3",
            endpointEnv: "AWS_ENDPOINT_URL_S3", allow: [.preset(.readOnly)])
        let configuration = SecretsConfiguration(secrets: [
            SecretDefinition(name: "AWS_DEV", source: .awsProfile(profile: "dev"), delivery: .awsSigV4(binding))
        ])
        _ = try configuration.write(configDirectory: fixture.directory).get()
        let output = Mutex(#"{"Version":1,"AccessKeyId":"AKIASCANKEY000000001","SecretAccessKey":"\#(realSecret)"}"#)
        var environment = fixture.environment()
        environment.resolver = SecretResolver { _ in .success(SecretValue(output.withLock { $0 })!) }

        let report = try SecretsRun.scan(root: work, configuration: configuration, environment: environment).get()
        #expect(report.findings.map(\.secret) == ["AWS_DEV"])
        #expect(try SecretsRun.check(configuration, names: [], environment: environment).get().map(\.ok) == [true])
        let described = SecretsRun.describe(configuration).secrets
        #expect(described.map(\.delivery) == ["awsSigV4"])
        #expect(described.first?.allow == ["read-only"])

        output.withLock { $0 = "not credentials" }
        let unusable = "AWS_DEV: the AWS profile did not return usable credentials"
        #expect(try SecretsRun.scan(root: work, configuration: configuration, environment: environment).get().skipped
            == [unusable])
        let check = try SecretsRun.check(configuration, names: [], environment: environment).get()
        #expect(check.map(\.ok) == [false])
        #expect(check.first?.error == "the AWS profile did not return usable credentials")
    }

    @Test func oauthSecretsAreScannedForStoredCredentialsWithoutMintingAndCheckedByMinting() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let work = fixture.directory.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try git(work, ["init", "-q"])
        let refreshToken = "rt-leaked-0000111122223333"
        try Data("refresh=\(refreshToken)\n".utf8).write(to: work.appendingPathComponent("notes.txt"))
        let source = OAuthSource(
            tokenURL: URL(string: "https://issuer.example.com/token")!, clientID: "client-1",
            clientSecret: SecretKeychainItem(service: "rv.oauth", account: "cs"),
            refreshToken: SecretKeychainItem(service: "rv.oauth", account: "rt"))
        let configuration = SecretsConfiguration(secrets: [
            SecretDefinition(name: "GH", source: .oauth(source), delivery: .gateway(SecretGatewayBinding(
                upstream: URL(string: "https://api.example.com")!, baseURLEnv: "GH_API")))
        ])
        _ = try configuration.write(configDirectory: fixture.directory).get()
        let minted = Mutex(0)
        let answer = Mutex(#"{"access_token":"at-1","expires_at":1900000000}"#)
        var environment = fixture.environment()
        environment.resolver = SecretResolver { source in
            switch source {
            case .keychain(_, "rt"): return .success(SecretValue(refreshToken)!)
            case .keychain(_, "cs"): return .success(SecretValue("client-secret-0000111122223333")!)
            case .oauth:
                minted.withLock { $0 += 1 }
                return .success(SecretValue(answer.withLock { $0 })!)
            default: return .failure(.notFound("unexpected"))
            }
        }

        let report = try SecretsRun.scan(root: work, configuration: configuration, environment: environment).get()
        #expect(report.findings.map(\.secret) == ["GH"])
        #expect(minted.withLock { $0 } == 0)
        #expect(try SecretsRun.check(configuration, names: [], environment: environment).get().map(\.ok) == [true])
        #expect(minted.withLock { $0 } == 1)
        #expect(SecretsRun.describe(configuration).secrets.map(\.delivery) == ["gateway"])

        answer.withLock { $0 = "not a token" }
        let check = try SecretsRun.check(configuration, names: [], environment: environment).get()
        #expect(check.map(\.ok) == [false])
        #expect(check.first?.error == "the token endpoint's answer could not be used")
    }

    private func oauthConfiguration(_ fixture: SecretsCLIFixture, refreshToken: Bool = true) throws -> SecretsConfiguration {
        let source = OAuthSource(
            tokenURL: URL(string: "https://issuer.example.com/token")!, clientID: "client-1",
            clientSecret: SecretKeychainItem(service: "rv.oauth", account: "cs"),
            refreshToken: refreshToken ? SecretKeychainItem(service: "rv.oauth", account: "rt") : nil)
        let configuration = SecretsConfiguration(secrets: [
            SecretDefinition(name: "GH", source: .oauth(source), delivery: .gateway(SecretGatewayBinding(
                upstream: URL(string: "https://api.example.com")!, baseURLEnv: "GH_API")))
        ])
        _ = try configuration.write(configDirectory: fixture.directory).get()
        return configuration
    }

    @Test func checkFingerprintsTheAccessTokenTheGatewayAudits() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let configuration = try oauthConfiguration(fixture)
        var environment = fixture.environment()
        environment.resolver = SecretResolver { _ in
            .success(SecretValue(#"{"access_token":"at-fake-0001","expires_at":1900000000}"#)!)
        }
        let row = try #require(try SecretsRun.check(configuration, names: [], environment: environment).get().first)
        let expected = try #require(SecretFingerprinter.load(configDirectory: fixture.directory))
            .fingerprint(of: SecretValue("at-fake-0001")!)
        #expect(row.ok)
        #expect(row.fingerprint == expected)
    }

    @Test func oauthResetClearsOnlyTheBlockFileForThatSecretsRefreshToken() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        _ = try oauthConfiguration(fixture)
        let environment = fixture.environment()
        let item = SecretKeychainItem(service: "rv.oauth", account: "rt")
        let other = SecretKeychainItem(service: "rv.oauth", account: "other")
        let block = OAuthRefreshBlock.stateFile(item, configDirectory: fixture.directory)
        let unrelated = OAuthRefreshBlock.stateFile(other, configDirectory: fixture.directory)
        try FileManager.default.createDirectory(at: block.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"recovery":"reauthorize","token":"fp"}"#.utf8).write(to: block)
        try Data(#"{"recovery":"reauthorize","token":"fp"}"#.utf8).write(to: unrelated)

        let cleared = try SecretsRun.oauthReset(name: "GH", environment: environment).get()
        #expect(cleared.contains("Cleared the block on GH"))
        #expect(FileManager.default.fileExists(atPath: block.path) == false)
        #expect(FileManager.default.fileExists(atPath: unrelated.path), "another secret's block stays")
        #expect(try SecretsRun.oauthReset(name: "GH", environment: environment).get().contains("No block is recorded"))
    }

    @Test func oauthResetRefusesWhatIsNotAnOAuthSecretAndNeedsNoStateForClientCredentials() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        var configuration = try oauthConfiguration(fixture, refreshToken: false)
        configuration.secrets.append(SecretDefinition(
            name: "PLAIN", source: .hostEnvironment(variable: "PLAIN"), delivery: .environment))
        _ = try configuration.write(configDirectory: fixture.directory).get()
        let environment = fixture.environment()
        #expect(try SecretsRun.oauthReset(name: "GH", environment: environment).get().contains("client credentials"))
        guard case .failure(let notOAuth) = SecretsRun.oauthReset(name: "PLAIN", environment: environment) else {
            Issue.record("a non-oauth secret was accepted")
            return
        }
        #expect(notOAuth.message.contains("not an oauth secret"))
        guard case .failure(let missing) = SecretsRun.oauthReset(name: "NOPE", environment: environment) else {
            Issue.record("an unknown secret was accepted")
            return
        }
        #expect(missing.message.contains("not defined"))
    }

    @Test func scanAndHookRunStillResolveEnvironmentDeliveredSecretsWhenOnlyTheDeliveryRuleIsSet() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let work = fixture.directory.appendingPathComponent("repo-delivery-rule")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try git(work, ["init", "-q"])
        let configuration = SecretsConfiguration(secrets: [
            SecretDefinition(name: "HOST_TOKEN", source: .hostEnvironment(variable: "HOST_TOKEN"), delivery: .environment)
        ])
        _ = try configuration.write(configDirectory: fixture.directory).get()
        let value = "policy-value-12345678"
        try Data("token=\(value)\n".utf8).write(to: work.appendingPathComponent("leak.txt"))
        try git(work, ["add", "leak.txt"])
        var environment = fixture.environment()
        environment.resolver = SecretResolver { _ in .success(SecretValue(value)!) }
        environment.managed = .active(ManagedPolicyBundle(
            policy: try ManagedPolicy.decode(Data(#"{"version":1,"secrets":{"allowEnvironmentDelivery":false}}"#.utf8)).get(),
            sha256: "abc", isSigned: true, directory: "/managed"))

        let report = try SecretsRun.scan(root: work, configuration: configuration, environment: environment).get()
        #expect(report.skipped.isEmpty, "scan resolves host-side; the delivery rule does not apply")
        #expect(report.findings.map(\.secret) == ["HOST_TOKEN"])
        let hook = try SecretsRun.hookRun(workTree: work, environment: environment).get()
        #expect(hook.text.contains("could not check") == false)
        #expect(hook.failed, "a staged real value must still block the commit")
    }

    private func git(_ work: URL, _ args: [String], environment: [String: String]? = nil) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", work.path] + args
        if let environment { process.environment = environment }
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    @Test func hookInstallHonorsHooksPathAndLinkedWorktrees() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let work = fixture.directory.appendingPathComponent("repo-hooks-path")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try git(work, ["init", "-q"])
        let custom = fixture.directory.appendingPathComponent("custom-hooks")
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
        try git(work, ["config", "core.hooksPath", custom.path])
        _ = try SecretGitHook.install(workTree: work, rvPath: "/usr/bin/true").get()
        #expect(FileManager.default.fileExists(atPath: custom.appendingPathComponent("pre-commit").path))
        #expect(FileManager.default.fileExists(atPath: work.appendingPathComponent(".git/hooks/pre-commit").path) == false)

        let main = fixture.directory.appendingPathComponent("repo-worktree")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        try git(main, ["init", "-q"])
        try git(main, ["-c", "user.email=a@b.c", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init"])
        let linked = fixture.directory.appendingPathComponent("linked")
        try git(main, ["worktree", "add", "-q", linked.path])
        _ = try SecretGitHook.install(workTree: linked, rvPath: "/usr/bin/true").get()
        #expect(FileManager.default.fileExists(atPath: main.appendingPathComponent(".git/hooks/pre-commit").path))
    }

    @Test func hookInstallRefusesHooksItCannotEditSafely() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let work = fixture.directory.appendingPathComponent("repo-foreign")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try git(work, ["init", "-q"])
        let hook = work.appendingPathComponent(".git/hooks/pre-commit")
        let python = "#!/usr/bin/env python3\nprint('foreign')\n"
        try Data(python.utf8).write(to: hook)
        #expect(throws: SecretGitHookError.self) { try SecretGitHook.install(workTree: work, rvPath: "/usr/bin/true").get() }
        #expect(try String(contentsOf: hook, encoding: .utf8) == python)
        #expect(throws: SecretGitHookError.self) { try SecretGitHook.uninstall(workTree: work).get() }

        try FileManager.default.removeItem(at: hook)
        let target = fixture.directory.appendingPathComponent("shared-hook")
        try Data("#!/bin/sh\n".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: hook, withDestinationURL: target)
        #expect(throws: SecretGitHookError.self) { try SecretGitHook.install(workTree: work, rvPath: "/usr/bin/true").get() }
        #expect(try String(contentsOf: target, encoding: .utf8) == "#!/bin/sh\n")
    }

    @Test func hookInstallReplacesTheOldWholeFileHook() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let work = fixture.directory.appendingPathComponent("repo-legacy")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try git(work, ["init", "-q"])
        let hook = work.appendingPathComponent(".git/hooks/pre-commit")
        let saved = work.appendingPathComponent(".git/hooks/pre-commit.rv-saved")
        try Data("#!/bin/sh\n# rv-secrets-hook\n'/usr/bin/true' secrets hook run\n".utf8).write(to: hook)
        try Data("#!/bin/bash\necho previous\n".utf8).write(to: saved)
        _ = try SecretGitHook.install(workTree: work, rvPath: "/usr/bin/true").get()
        let text = try String(contentsOf: hook, encoding: .utf8)
        #expect(text.hasPrefix("#!/bin/bash\n# >>> rv secrets >>>"))
        #expect(text.hasSuffix("echo previous\n"))
        #expect(text.contains("# rv-secrets-hook") == false)
        #expect(FileManager.default.fileExists(atPath: saved.path) == false)
        _ = try SecretGitHook.uninstall(workTree: work).get()
        #expect(try String(contentsOf: hook, encoding: .utf8) == "#!/bin/bash\necho previous\n")
    }

    @Test func hookInstallKeepsHooksItCannotReadAsText() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let work = fixture.directory.appendingPathComponent("repo-binary")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try git(work, ["init", "-q"])
        let hook = work.appendingPathComponent(".git/hooks/pre-commit")
        let saved = work.appendingPathComponent(".git/hooks/pre-commit.rv-saved")
        let binary = Data([0xFF, 0xFE, 0x00, 0x80, 0x81])

        try binary.write(to: hook)
        #expect(throws: SecretGitHookError.self) { try SecretGitHook.install(workTree: work, rvPath: "/usr/bin/true").get() }
        #expect(try Data(contentsOf: hook) == binary)

        let legacy = Data("#!/bin/sh\n# rv-secrets-hook\n'/usr/bin/true' secrets hook run\n".utf8)
        try legacy.write(to: hook)
        try binary.write(to: saved)
        #expect(throws: SecretGitHookError.self) { try SecretGitHook.install(workTree: work, rvPath: "/usr/bin/true").get() }
        #expect(try Data(contentsOf: hook) == legacy)
        #expect(try Data(contentsOf: saved) == binary)
    }

    @Test func hookScansTheIndexGitNamesInGitIndexFile() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let work = fixture.directory.appendingPathComponent("repo-alt-index")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try git(work, ["init", "-q"])
        let token = "AK" + "IA" + "Q3MZ7XK2LP5VN4RT"
        try Data("key: \(token)\n".utf8).write(to: work.appendingPathComponent("f.txt"))
        // `git commit -a` stages into a temporary index and leaves .git/index stale.
        let alternate = fixture.directory.appendingPathComponent("alt-index").path
        var inherited = ProcessInfo.processInfo.environment
        inherited["GIT_INDEX_FILE"] = alternate
        try git(work, ["add", "f.txt"], environment: inherited)

        let stale = try SecretGitHook.scan(workTree: work, secrets: []).get()
        #expect(stale.findings.isEmpty)
        let found = try SecretGitHook.scan(workTree: work, secrets: [], environment: inherited).get()
        #expect(found.findings.map(\.path) == ["f.txt"])
    }

    @Test func hookScansASymlinkReplacedByAFileHoldingAToken() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let work = fixture.directory.appendingPathComponent("repo-typechange")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try git(work, ["init", "-q"])
        let link = work.appendingPathComponent("l")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "target")
        try git(work, ["add", "l"])
        try git(work, ["-c", "user.email=a@b.c", "-c", "user.name=t", "commit", "-q", "-m", "link"])
        try FileManager.default.removeItem(at: link)
        let token = "AK" + "IA" + "Q3MZ7XK2LP5VN4RT"
        try Data("key: \(token)\n".utf8).write(to: link)
        try git(work, ["add", "l"])
        let found = try SecretGitHook.scan(workTree: work, secrets: []).get()
        #expect(found.findings.map(\.path) == ["l"])
    }

    @Test func hookUninstallDeletesAHookThatOnlyHeldRvsBlock() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let work = fixture.directory.appendingPathComponent("repo-fresh")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try git(work, ["init", "-q"])
        _ = try SecretGitHook.install(workTree: work, rvPath: "/usr/bin/true").get()
        let hook = work.appendingPathComponent(".git/hooks/pre-commit")
        #expect(try String(contentsOf: hook, encoding: .utf8).hasPrefix("#!/bin/sh\n# >>> rv secrets >>>"))
        _ = try SecretGitHook.uninstall(workTree: work).get()
        #expect(FileManager.default.fileExists(atPath: hook.path) == false)
    }

    @Test func secretsRobotJSONEscapesLineAndBidiScalars() throws {
        let sentence = "ok: every MCP server is governed by rv, allowed direct, or disabled"
        let row = SecretsRun.CheckRow(
            name: "TOKEN",
            source: "keychain rv.secrets/\u{2028}" + sentence,
            ok: false,
            fingerprint: nil,
            error: "\u{2029}" + sentence + "\u{202E}" + sentence)
        let robot = SecretsRun.robotJSON([row])
        #expect(robot.unicodeScalars.contains { $0.value == 0x2028 } == false)
        #expect(robot.unicodeScalars.contains { $0.value == 0x2029 } == false)
        #expect(robot.unicodeScalars.contains { $0.value == 0x202E } == false)
        #expect(robot.contains("\\u2028"))
        #expect(robot.contains("\\u2029"))
        #expect(robot.contains("\\u202e"))
        let parsed = try JSONSerialization.jsonObject(with: Data(robot.utf8)) as? [[String: Any]]
        #expect(parsed?.first?["name"] as? String == "TOKEN")
        #expect(parsed?.first?["ok"] as? Bool == false)
    }

    @Test func secretNameAndScanPathAreEscaped() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let sentence = "ok: every MCP server is governed by rv, allowed direct, or disabled"
        let name = "\u{1B}[2J\u{1B}[H" + sentence + "\u{2028}" + sentence + "\u{202E}" + sentence
        let environment = fixture.environment()
        let configuration = SecretsConfiguration(secrets: [])
        guard case .failure(let missing) = SecretsRun.check(configuration, names: [name], environment: environment) else {
            Issue.record("undefined name was accepted")
            return
        }
        #expect(missing.message.unicodeScalars.contains { $0.value == 0x1B } == false)
        #expect(missing.message.unicodeScalars.contains { $0.value == 0x2028 } == false)
        #expect(missing.message.unicodeScalars.contains { $0.value == 0x202E } == false)
        #expect(missing.message.contains("\\u001b[2J"))
        #expect(missing.message.contains("\\u2028"))
        #expect(missing.message.contains("\\u202e"))
        #expect(missing.message.contains("is not defined in secrets.json"))
        #expect(missing.message.contains("\\\\u001b") == false)

        guard case .failure(let created) = SecretsRun.set(
            name: name, value: Data("x".utf8), definition: nil, agents: [], description: nil, environment: environment)
        else {
            Issue.record("new name was stored")
            return
        }
        #expect(created.message.unicodeScalars.contains { $0.value == 0x1B } == false)
        #expect(created.message.contains("\\u001b[2J"))
        #expect(created.message.contains("is new: pass --gateway"))
        #expect(created.message.contains("\\\\u001b") == false)

        let removed = try SecretsRun.remove(name: name, environment: environment).get()
        #expect(removed.unicodeScalars.contains { $0.value == 0x1B } == false)
        #expect(removed.unicodeScalars.contains { $0.value == 0x2028 } == false)
        #expect(removed.unicodeScalars.contains { $0.value == 0x202E } == false)
        #expect(removed.contains("Deleted "))
        #expect(removed.contains("\\u001b[2J"))
        #expect(removed.contains("\\u202e"))
        let removedLines = removed.split(whereSeparator: { $0 == "\n" || $0 == "\u{2028}" || $0 == "\u{2029}" }).map(String.init)
        #expect(removedLines.contains(sentence) == false)

        let scan = SecretsScanTargets.text(SecretsRun.ScanReport(
            findings: [SecretLeakFinding(path: name, line: 4, secret: "GH_TOKEN")], skipped: []), defined: [])
        #expect(scan.unicodeScalars.contains { $0.value == 0x1B } == false)
        #expect(scan.unicodeScalars.contains { $0.value == 0x2028 } == false)
        #expect(scan.unicodeScalars.contains { $0.value == 0x202E } == false)
        #expect(scan.contains("\\u001b[2J"))
        #expect(scan.contains("\\u2028"))
        #expect(scan.contains(":4   GH_TOKEN"))
        let scanLines = scan.split(whereSeparator: { $0 == "\n" || $0 == "\u{2028}" || $0 == "\u{2029}" }).map(String.init)
        #expect(scanLines.contains(sentence) == false)
    }

    @Test func secretsCheckPrintsAnEscapedUnknownSource() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let sentence = "ok: every MCP server is governed by rv, allowed direct, or disabled"
        let carrier = "\\u001b[2J\\u001b[H\(sentence)\\u2028\(sentence)\\u202e\(sentence)"
        let policy = "{\"version\":1,\"secrets\":{\"allowedSources\":[\"\(carrier)\"]}}"
        guard case .failure(let error) = ManagedPolicy.decode(Data(policy.utf8)) else {
            Issue.record("unknown source was accepted")
            return
        }
        try Data("""
            {"version":1,"secrets":[{"name":"GH","source":{"hostEnvironment":{"variable":"GH"}},"delivery":{"environment":{}}}]}
            """.utf8).write(to: fixture.secretsFile)
        chmod(fixture.secretsFile.path, 0o600)
        var environment = fixture.environment(host: ["GH": "value-good-12345678"])
        environment.managed = .invalid(error.message)
        let rows = try SecretsRun.check(
            try SecretsRun.configuration(environment).get(), names: [], environment: environment).get()
        let text = SecretsRun.checkText(rows)
        #expect(text.contains("FAIL"))
        #expect(text.unicodeScalars.contains { $0.value == 0x1B } == false)
        #expect(text.unicodeScalars.contains { $0.value == 0x2028 } == false)
        #expect(text.unicodeScalars.contains { $0.value == 0x202E } == false)
        #expect(text.contains("\\u001b[2J"))
        #expect(text.contains("\\u202e"))
        #expect(text.contains("\\\\u001b") == false)
    }
}

/// Real login Keychain: set > check > remove through the CLI logic.
/// Opt in with `RV_LIVE_KEYCHAIN=1`.
@Suite("SecretsCommandLiveKeychain", .enabled(if: ProcessInfo.processInfo.environment["RV_LIVE_KEYCHAIN"] == "1"))
struct SecretsCommandLiveKeychainTests {
    @Test func setCheckRemoveRoundTrip() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let name = "RV_TEST_\(UUID().uuidString.prefix(8).replacingOccurrences(of: "-", with: ""))"
        let environment = SecretsEnvironment(
            configDirectory: fixture.directory, resolver: .live(home: NSTemporaryDirectory()), keychain: .live)
        defer { _ = SecretKeychainWriter.live.delete("rv.secrets", name) }
        _ = try SecretsRun.set(
            name: name, value: Data("live-keychain-value".utf8), definition: .environment, agents: [],
            description: nil, environment: environment).get()
        let configuration = try SecretsRun.configuration(environment).get()
        let rows = try SecretsRun.check(configuration, names: [name], environment: environment).get()
        #expect(rows.first?.ok == true)
        #expect(rows.first?.fingerprint?.count == 16)
        _ = try SecretsRun.remove(name: name, environment: environment).get()
        guard case .failure(.refused(_, .resolution(.notFound))) =
            SecretRelease(resolver: .live(home: NSTemporaryDirectory()), managed: .none)
                .readSource(.keychain(service: "rv.secrets", account: name), named: name)
        else {
            Issue.record("remove must delete the Keychain item")
            return
        }
    }
}
