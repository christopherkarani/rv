import ArgumentParser
import Foundation
import RVHistory
import RVIsolation
import RVPolicy
import Testing
@testable import RVCLI
@testable import RVSecrets
import Synchronization

/// `rv keys forget NAME` (v6b "Forget, with a safety net", Q1 name) and
/// the typo check `rv secrets remove` gained.
@Suite("rv keys forget")
struct KeysForgetTests {
    func fixture() throws -> SecretsCLIFixture {
        let fixture = try SecretsCLIFixture()
        try SecretsEditTests.seed(fixture.environment())
        return fixture
    }

    func forget(
        _ fixture: SecretsCLIFixture, _ name: String, watchesStore: Bool = true,
        owner: KeyOwnerSteps = SecretsEditTests.owner(), capture: CLIOutputCapture
    ) async throws -> Int32 {
        try await withCLIProcess(output: capture) {
            await KeysForgetRun.run(name: name, secrets: fixture.environment(), owner: owner, watchesStore: watchesStore)
        }
    }

    func defined(_ fixture: SecretsCLIFixture) throws -> [String] {
        try SecretsRun.configuration(fixture.environment()).get().secrets.map(\.name)
    }

    func item(_ fixture: SecretsCLIFixture, _ account: String) -> String? {
        fixture.keychain.items.withLock { $0["\(SecretKeychain.service)/\(account)"] }.map { String(decoding: $0, as: UTF8.self) }
    }

    @Test func forgets_andSaysWhatHappensToRunningAgents() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        let capture = CLIOutputCapture()
        #expect(try await forget(fixture, "GITHUB_TOKEN", capture: capture) == 0)
        #expect(capture.stdout == """
              Forget GITHUB_TOKEN? ⏎   password · ✓
            ✓ Forgot GITHUB_TOKEN · running agents lose it on their next call
            > rv keys

            """)
        #expect(capture.stderr.isEmpty)
        #expect(try defined(fixture) == ["OPEN_KEY", "ENV_KEY"])
        #expect(item(fixture, "GITHUB_TOKEN") == nil)
    }

    /// The secrets.json write records how the owner was checked.
    @Test func theForget_isAuthorizedByTheOwner() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        let before = AuditLedger(configDirectory: fixture.directory).events(AuditFilter()).count
        #expect(try await forget(fixture, "GITHUB_TOKEN", capture: CLIOutputCapture()) == 0)
        let added = AuditLedger(configDirectory: fixture.directory).events(AuditFilter()).dropFirst(before)
        #expect(added.isEmpty == false)
        #expect(added.allSatisfy { $0.detail["authorized_by"] == OwnerConfirmation.testAuthorization }, "\(added)")
    }

    @Test func whereTheStoreIsNotWatched_itDoesNotClaimACutOff() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        let capture = CLIOutputCapture()
        #expect(try await forget(fixture, "GITHUB_TOKEN", watchesStore: false, capture: capture) == 0)
        #expect(capture.stdout.contains("✓ Forgot GITHUB_TOKEN · agents already running keep it until they stop\n"))
    }

    @Test func anEnvironmentKey_staysWithRunningAgents() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        let capture = CLIOutputCapture()
        #expect(try await forget(fixture, "ENV_KEY", capture: capture) == 0)
        #expect(capture.stdout.contains("✓ Forgot ENV_KEY · agents already running keep it until they stop\n"))
        #expect(item(fixture, "ENV_KEY") == nil)
    }

    @Test func whatRunningAgentsDo_byDeliveryAndSource() {
        let gateway = SecretDelivery.gateway(SecretGatewayBinding(
            upstream: URL(string: "https://api.acme.com")!, baseURLEnv: "ACME_BASE_URL"))
        let own = SecretDefinition(name: "A", source: KeysForgetRun.ownSource("A"), delivery: gateway)
        let vault = SecretDefinition(name: "B", source: .onePassword(reference: "op://x/y/z"), delivery: gateway)
        let env = SecretDefinition(name: "C", source: KeysForgetRun.ownSource("C"), delivery: .environment)
        #expect(KeysForgetRun.runningAgents(own, watchesStore: true) == .loseItOnNextCall)
        #expect(KeysForgetRun.runningAgents(own, watchesStore: false) == .keepItUntilTheyStop)
        #expect(KeysForgetRun.runningAgents(vault, watchesStore: true) == .keepItUntilTheyStop)
        #expect(KeysForgetRun.runningAgents(env, watchesStore: true) == .keepItUntilTheyStop)
        #expect(KeysForgetRun.forgotText(vault, running: .keepItUntilTheyStop, profiles: ["ci"]) == """
            ✓ Forgot B · agents already running keep it until they stop
              Its value stays at op://x/y/z; rv no longer uses it.
              Profiles ci still list it; their launches fail until you take it out.
            > rv keys

            """)
    }

    @Test func aTypoIsCaught_beforeAnyPrompt() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        let capture = CLIOutputCapture()
        #expect(try await forget(fixture, "GITHUB_TOKNE", owner: SecretsEditTests.owner(tty: false), capture: capture) == 2)
        #expect(capture.stderr == "✕ No key called GITHUB_TOKNE. Did you mean GITHUB_TOKEN?\n")
        #expect(capture.stdout.isEmpty)
        #expect(try defined(fixture) == ["GITHUB_TOKEN", "OPEN_KEY", "ENV_KEY"])
    }

    @Test func aNameNothingIsCloseTo_listsTheKeys() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        let capture = CLIOutputCapture()
        #expect(try await forget(fixture, "NOPE", capture: capture) == 2)
        #expect(capture.stderr == "✕ No key called NOPE.\n> rv keys\n")
    }

    /// `rv keys forget` with no name and no picker (a pipe, an agent): the
    /// usage error names each key's exact command; no question is asked.
    @Test func noName_offATerminal_listsTheCommands() throws {
        let error = KeysForgetRun.nameMissing(["GITHUB_TOKEN", "OPEN_KEY"])
        #expect(error.what == "Name the key to forget.")
        #expect(error.examples == ["rv keys forget GITHUB_TOKEN", "rv keys forget OPEN_KEY"])
        #expect(KeysForgetRun.nameMissing([]).examples == ["rv keys"])
        #expect(try KeysForget.parse([]).name == nil)
    }

    @Test func anAgentOrARefusalForgetsNothing() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        for owner in [
            SecretsEditTests.owner(tty: false), SecretsEditTests.owner(environment: ["CODEX_THREAD_ID": "1"]),
            SecretsEditTests.owner(approves: false), SecretsEditTests.owner(answer: "no"),
        ] {
            let capture = CLIOutputCapture()
            let code = try await forget(fixture, "GITHUB_TOKEN", owner: owner, capture: capture)
            #expect(code == OwnerConfirmation.refusalExitCode)
        }
        #expect(try defined(fixture) == ["GITHUB_TOKEN", "OPEN_KEY", "ENV_KEY"])
        #expect(item(fixture, "GITHUB_TOKEN") == "ghp_fake_edit")
    }

    @Test func anAgentIsToldWhereItRuns() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        let capture = CLIOutputCapture()
        let code = try await forget(
            fixture, "GITHUB_TOKEN", owner: SecretsEditTests.owner(environment: ["CLAUDECODE": "1"]), capture: capture)
        #expect(code == OwnerConfirmation.refusalExitCode)
        #expect(capture.stderr == "✕ rv keys forget runs only in your own terminal, not inside Claude. Nothing changed.\n")
    }

    @Test func secretsRemove_catchesATypo_andOtherwiseActsAsBefore() throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        #expect(SecretsRemoveCheck.refusal(name: "GITHUB_TOKNE", environment: environment)
            == "✕ No key called GITHUB_TOKNE. Did you mean GITHUB_TOKEN?\n")
        // Nothing close and no metadata: unknown, so removed as before.
        #expect(SecretsRemoveCheck.refusal(name: "TYPO_KEY", environment: environment) == nil)
        #expect(SecretsRemoveCheck.refusal(name: "GITHUB_TOKEN", environment: environment) == nil)
        // A value left in rv's store with no definition can still be cleaned up.
        _ = fixture.keychain.writer.store(SecretKeychain.service, "ORPHAN", Data("x".utf8))
        #expect(SecretsRemoveCheck.refusal(name: "ORPHAN", environment: environment) == nil)
        // A stray item close to a kept name is still removable: the store says it is there.
        _ = fixture.keychain.writer.store(SecretKeychain.service, "GITHUB_TOKNE", Data("x".utf8))
        #expect(SecretsRemoveCheck.refusal(name: "GITHUB_TOKNE", environment: environment) == nil)
        #expect(try SecretsRun.remove(name: "GITHUB_TOKEN", environment: environment).get()
            == "Deleted GITHUB_TOKEN from \(SecretKeychain.storeName) (rv.secrets).\nRemoved GITHUB_TOKEN from secrets.json.\n")
    }

    /// With no name, a secrets.json rv can't read is said, not taken for
    /// "rv keeps no keys yet".
    @Test func anUnreadableStoreIsNotNoKeys() throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        #expect(try KeysForgetRun.names(fixture.environment()).get() == ["GITHUB_TOKEN", "OPEN_KEY", "ENV_KEY"])
        try Data("{ not json".utf8).write(to: fixture.directory.appendingPathComponent(SecretsConfiguration.fileName))
        guard case .failure(let failure) = KeysForgetRun.names(fixture.environment()) else {
            Issue.record("expected the configuration error")
            return
        }
        #expect(failure.message.hasPrefix("rv keys forget: "))
        #expect(failure.exitCode != 0)
    }
}
