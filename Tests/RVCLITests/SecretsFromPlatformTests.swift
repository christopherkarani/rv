import Foundation
import RVPolicy
import Synchronization
import Testing
@testable import RVCLI
@testable import RVSecrets

/// `rv secrets add NAME --from platform://`: rv reads no key, so the live
/// call with a stand-in is what says whether the platform adds one.
@Suite("--from platform://")
struct SecretsFromPlatformTests {
    private func environment(_ fixture: SecretsCLIFixture, _ variables: [String: String] = [:]) -> SecretsEnvironment {
        var environment = fixture.environment()
        environment.resolver = .live(environment: variables, home: "/nonexistent-home")
        return environment
    }

    private func add(
        _ name: String, _ reference: String = "platform://", definition: SecretsRun.Definition? = nil,
        environment: SecretsEnvironment, checker: KeyChecker, owner: KeepOwnerCheck = .approves
    ) async -> KeepRun.Outcome {
        await SecretsFromRun.run(
            name: name, reference: reference, definition: definition, description: nil, environment: environment,
            checker: checker, owner: owner)
    }

    @Test func theLiveCallCarriesTheStandInAndSaysThatItWorks() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let sent = Mutex<[String]>([])
        let checker = KeyChecker { probe, value in
            sent.withLock { $0.append(probe.headers(for: value)["Authorization"] ?? "") }
            return .works(200)
        }
        let outcome = await add("OPENAI_API_KEY", environment: environment(fixture), checker: checker)
        #expect(outcome == KeepRun.Outcome(text: """
            ✓ OPENAI_API_KEY stays with your platform · checked live (200)
              sends to api.openai.com · any method and path
            > Use it: rv run --secret OPENAI_API_KEY -- <command>

            """, code: 0))
        #expect(sent.withLock { $0 } == ["Bearer \(SecretPlatformKey.standIn)"])
        let configuration = try SecretsRun.configuration(fixture.environment()).get()
        #expect(configuration.secret(named: "OPENAI_API_KEY")?.source == .platform(variable: nil))
        #expect(fixture.keychain.items.withLock { $0.isEmpty })
    }

    @Test func thePlatformsOwnStandInIsTheOneTried() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let theirs = "sbx-cs-9f8e7d6c5b4a"
        let sent = Mutex<[String]>([])
        let checker = KeyChecker { probe, value in
            sent.withLock { $0.append(probe.headers(for: value)["Authorization"] ?? "") }
            return .works(200)
        }
        let outcome = await add(
            "OPENAI_API_KEY", "platform://OPENAI_API_KEY",
            environment: environment(fixture, ["OPENAI_API_KEY": theirs]), checker: checker)
        #expect(outcome.code == 0)
        #expect(sent.withLock { $0 } == ["Bearer \(theirs)"])
        #expect(outcome.text.contains(theirs) == false)
        #expect(try String(contentsOf: fixture.secretsFile, encoding: .utf8).contains(theirs) == false)
    }

    @Test func aRefusalMeansThePlatformAddedNothing() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let outcome = await add("OPENAI_API_KEY", environment: environment(fixture), checker: .fixed(.rejected(401)))
        #expect(outcome == KeepRun.Outcome(text: """
            ✕ api.openai.com turned it down (401): your platform added no OPENAI_API_KEY to the request · nothing saved
            > Set the key up at your platform for this host, then try again

            """, code: 1))
        #expect(FileManager.default.fileExists(atPath: fixture.secretsFile.path) == false)
        let unset = await add(
            "OPENAI_API_KEY", "platform://OPENAI_API_KEY", environment: environment(fixture),
            checker: .fixed(.works(200)))
        #expect(unset.text == "✕ not found: host variable OPENAI_API_KEY is not set; it holds your platform's stand-in · nothing saved\n")
    }

    /// "read it" would claim a key rv has never seen.
    @Test func whatWasNotCheckedIsSaid() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let unknown = await add(
            "ACME_KEY", definition: .gateway(
                upstream: "https://api.acme.example", baseURLEnv: "ACME_URL", placeholderPrefix: ""),
            environment: environment(fixture), checker: .fixed(.works(200)))
        #expect(unknown.text.hasPrefix(
            "✓ ACME_KEY stays with your platform · not checked: rv knows no harmless call to try it with\n"))
        let offline = await add("ANTHROPIC_API_KEY", environment: environment(fixture), checker: .fixed(.offline))
        #expect(offline.text.hasPrefix("✓ ANTHROPIC_API_KEY stays with your platform · not checked live (offline)\n"))
    }

    @Test func theOwnerAndTheOrganizationAreAskedFirst() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let asked = Mutex<[String]>([])
        let refusing = KeepOwnerCheck { summary in
            asked.withLock { $0.append(summary) }
            return .refused("rv: owner check refused")
        }
        let probed = Mutex(0)
        let checker = KeyChecker { _, _ in
            probed.withLock { $0 += 1 }
            return .works(200)
        }
        let refused = await add("OPENAI_API_KEY", environment: environment(fixture), checker: checker, owner: refusing)
        #expect(refused.code == OwnerConfirmation.refusalExitCode)
        #expect(asked.withLock { $0 } == ["let rv use the OPENAI_API_KEY that your platform adds"])

        var governed = environment(fixture)
        governed.managed = .active(ManagedPolicyBundle(
            policy: try ManagedPolicy.decode(Data(#"{"version":1,"secrets":{"allowedSources":["keychain"]}}"#.utf8)).get(),
            sha256: "abc", isSigned: true, directory: "/managed"))
        let forbidden = await add("OPENAI_API_KEY", environment: governed, checker: checker, owner: refusing)
        #expect(forbidden.text
            == "✕ organization policy: OPENAI_API_KEY uses a platform source, which is not allowed · nothing saved\n")
        #expect(asked.withLock { $0.count } == 1)
        #expect(probed.withLock { $0 } == 0)
    }

    @Test func checkAndTheKindNoClaimNoValue() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = environment(fixture)
        #expect(await add("OPENAI_API_KEY", environment: environment, checker: .fixed(.works(200))).code == 0)
        let configuration = try SecretsRun.configuration(environment).get()
        let rows = try SecretsRun.check(configuration, names: [], environment: environment).get()
        #expect(rows == [SecretsRun.CheckRow(
            name: "OPENAI_API_KEY", source: "your platform", ok: true, fingerprint: nil, error: nil, heldByPlatform: true)])
        #expect(SecretsRun.checkText(rows) == "ok    OPENAI_API_KEY  no value in rv to check  your platform\n")
        #expect(SecretsKindNo.text(rows.first, secret: configuration.secrets.first) == """
            ◆ rv rv never shows a value. That's the point.
              ✓ OPENAI_API_KEY is with your platform, which adds it to requests; rv never has it
            > rv run --secret OPENAI_API_KEY -- <command>

            """)
        // Other sources print as before.
        let plain = SecretsRun.CheckRow(name: "A", source: "x", ok: true, fingerprint: nil, error: nil)
        #expect(SecretsRun.checkText([plain]) == "ok    A  fingerprint unavailable  x\n")
        #expect(SecretsRun.robotJSON([plain]).contains("heldByPlatform") == false)
    }
}
