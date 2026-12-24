import Foundation
import RVHistory
import RVIsolation
import RVPolicy
import Testing
@testable import RVCLI
@testable import RVSecrets

/// `rv secrets edit` (v6 "Widen a key without touching JSON") and the
/// `rv secrets set NAME --allow` pointer to it, on a temp config with a
/// fake keychain.
@Suite("rv secrets edit")
struct SecretsEditTests {
    /// GITHUB_TOKEN (github-read), OPEN_KEY (no rules), ENV_KEY (environment).
    static func seed(_ environment: SecretsEnvironment) throws {
        _ = try SecretsRun.set(
            name: "GITHUB_TOKEN", value: Data("ghp_fake_edit".utf8),
            definition: .gateway(
                upstream: "https://api.github.com", baseURLEnv: "GITHUB_API_URL", placeholderPrefix: "",
                allow: [.preset(.githubRead)]),
            agents: [], description: nil, environment: environment).get()
        _ = try SecretsRun.set(
            name: "OPEN_KEY", value: Data("open-fake".utf8),
            definition: .gateway(upstream: "https://api.acme.com", baseURLEnv: "ACME_BASE_URL", placeholderPrefix: ""),
            agents: [], description: nil, environment: environment).get()
        _ = try SecretsRun.set(
            name: "ENV_KEY", value: Data("env-fake".utf8), definition: .environment, agents: [], description: nil,
            environment: environment).get()
    }

    func fixture() throws -> SecretsCLIFixture {
        let fixture = try SecretsCLIFixture()
        try Self.seed(fixture.environment())
        return fixture
    }

    static func owner(answer: String? = "", approves: Bool = true, tty: Bool = true, environment: [String: String] = [:])
        -> KeyOwnerSteps
    {
        KeyOwnerSteps(
            terminal: KeysTerminal(isInteractive: { tty }, readAnswer: { answer }),
            style: .questionThenPassword, environment: environment,
            confirmOwner: { summary in
                guard approves else { throw OwnerConfirmation.Refused("\(summary) was not approved") }
                return OwnerApproval.test
            })
    }

    func edit(
        _ fixture: SecretsCLIFixture, name: String = "GITHUB_TOKEN", allow: [String] = [], remove: [String] = [],
        owner: KeyOwnerSteps = owner(), capture: CLIOutputCapture
    ) async throws -> Int32 {
        try await withCLIProcess(output: capture) {
            await SecretsEditRun.run(
                name: name, allow: try SecretsRun.allowances(allow).get(), remove: try SecretsRun.allowances(remove).get(),
                secrets: fixture.environment(), owner: owner)
        }
    }

    func allow(_ fixture: SecretsCLIFixture, _ name: String) throws -> [String] {
        let configuration = try SecretsRun.configuration(fixture.environment()).get()
        let secret = try #require(configuration.secret(named: name))
        return SecretsRun.gatewayScope(secret.delivery)?.allow ?? []
    }

    @Test func widensAKey_showingTheDiffFirst() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        let capture = CLIOutputCapture()
        let code = try await edit(fixture, allow: ["POST /graphql"], capture: capture)
        #expect(code == 0)
        #expect(capture.stdout == """
            ◆ rv GITHUB_TOKEN → api.github.com
                github-read
              + POST /graphql  reads and writes look the same here
              Save? ⏎   password · ✓
            ✓ Saved. New runs use it; agents already running keep the old rules until they restart.
            > Use it: rv run --secret GITHUB_TOKEN -- <command>

            """)
        #expect(capture.stderr.isEmpty)
        #expect(try allow(fixture, "GITHUB_TOKEN") == ["github-read", "POST /graphql"])
    }

    /// The secrets.json write records how the owner was checked.
    @Test func theSavedChange_isAuthorizedByTheOwner() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        let before = AuditLedger(configDirectory: fixture.directory).events(AuditFilter()).count
        #expect(try await edit(fixture, allow: ["POST /graphql"], capture: CLIOutputCapture()) == 0)
        let added = AuditLedger(configDirectory: fixture.directory).events(AuditFilter()).dropFirst(before)
        #expect(added.isEmpty == false)
        #expect(added.allSatisfy { $0.detail["authorized_by"] == OwnerConfirmation.testAuthorization }, "\(added)")
    }

    @Test func notes_flagWildcardsAndAnyMethod() {
        func note(_ text: String) -> String? { SecretsEditRun.note(GatewayAllowance(text)!) }
        #expect(note("POST /graphql") == "reads and writes look the same here")
        #expect(note("* /graphql") == "any method · reads and writes look the same here")
        #expect(note("DELETE /**") == "any path")
        #expect(note("GET /repos/**") == "any path under /repos")
        #expect(note("GET /repos/*/issues") == "matches more than one path")
        #expect(note("* /**") == "any method · any path")
        #expect(note("GET /user") == nil)
    }

    @Test func removesARule() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        let capture = CLIOutputCapture()
        #expect(try await edit(fixture, allow: ["GET /user"], remove: ["github-read"], capture: capture) == 0)
        #expect(capture.stdout.hasPrefix("""
            ◆ rv GITHUB_TOKEN → api.github.com
              - github-read
              + GET /user

            """))
        #expect(try allow(fixture, "GITHUB_TOKEN") == ["GET /user"])
    }

    @Test func aFirstRuleOnAnOpenKeySaysItNarrows() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        let plan = try SecretsEditRun.plan(
            SecretsRun.configuration(fixture.environment()).get(), name: "OPEN_KEY",
            allow: SecretsRun.allowances(["read-only"]).get(), remove: []
        ).get()
        #expect(SecretsEditRun.diffText(plan) == "◆ rv OPEN_KEY → api.acme.com\n  - any method and path\n  + read-only\n")
    }

    @Test func refusesToLeaveAKeyWithNoRules() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        let capture = CLIOutputCapture()
        #expect(try await edit(fixture, remove: ["github-read"], capture: capture) == 1)
        #expect(capture.stderr.contains("no rules, which allows any method and path. Nothing changed."))
        #expect(try allow(fixture, "GITHUB_TOKEN") == ["github-read"])
    }

    @Test func aTypoIsCaught_withExit2() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        let capture = CLIOutputCapture()
        #expect(try await edit(fixture, name: "GITHUB_TOKNE", allow: ["POST /graphql"], capture: capture) == 2)
        #expect(capture.stderr == "✕ No key called GITHUB_TOKNE. Did you mean GITHUB_TOKEN?\n")
        #expect(capture.stdout.isEmpty)
    }

    @Test func anEnvironmentKeyHasNoRules() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        let capture = CLIOutputCapture()
        #expect(try await edit(fixture, name: "ENV_KEY", allow: ["read-only"], capture: capture) == 1)
        #expect(capture.stderr.contains("environment variable"))
    }

    @Test func aRuleAlreadyThereChangesNothing_andAsksNoOne() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        let capture = CLIOutputCapture()
        #expect(try await edit(fixture, allow: ["github-read"], owner: Self.owner(tty: false), capture: capture) == 0)
        #expect(capture.stdout == "✓ GITHUB_TOKEN already has github-read. Nothing changed.\n")
    }

    @Test func anAgentOrAPipeIsRefused_beforeAnyPrompt() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        for owner in [Self.owner(tty: false), Self.owner(environment: ["CLAUDECODE": "1"])] {
            let capture = CLIOutputCapture()
            #expect(try await edit(fixture, allow: ["POST /graphql"], owner: owner, capture: capture) == OwnerConfirmation.refusalExitCode)
            #expect(capture.stdout.isEmpty)
            #expect(capture.stderr.hasPrefix("✕ rv secrets edit "))
            #expect(capture.stderr.hasSuffix("Nothing changed.\n"))
        }
        #expect(try allow(fixture, "GITHUB_TOKEN") == ["github-read"])
    }

    @Test func aRefusedOwnerCheckSavesNothing() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        for owner in [Self.owner(approves: false), Self.owner(answer: "n")] {
            let capture = CLIOutputCapture()
            #expect(try await edit(fixture, allow: ["POST /graphql"], owner: owner, capture: capture) == OwnerConfirmation.refusalExitCode)
            #expect(capture.stdout.hasSuffix("  Nothing changed.\n"))
        }
        #expect(try allow(fixture, "GITHUB_TOKEN") == ["github-read"])
    }

    @Test func setWithAllowOnAKnownKeyPointsAtEdit() throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        let configuration = try SecretsRun.configuration(fixture.environment()).get()
        let text = SecretsEditRun.setRedirect(
            name: "GITHUB_TOKEN", allow: ["POST /graphql"], configuration: configuration, definition: nil, agents: [],
            description: nil)
        #expect(text == """
            ✕ GITHUB_TOKEN is already defined.

              Change its rules with:
                rv secrets edit GITHUB_TOKEN --allow "POST /graphql"

            """)
        // A new key, or no --allow, goes on as before.
        #expect(SecretsEditRun.setRedirect(
            name: "NEW_KEY", allow: ["read-only"], configuration: configuration, definition: nil, agents: [],
            description: nil) == nil)
        #expect(SecretsEditRun.setRedirect(
            name: "GITHUB_TOKEN", allow: [], configuration: configuration, definition: nil, agents: [],
            description: nil) == nil)
    }

    @Test func quotesARuleTheShellWouldRead() {
        #expect(SecretsEditRun.quoted("POST /graphql") == "\"POST /graphql\"")
        #expect(SecretsEditRun.quoted("GET /$x") == "'GET /$x'")
    }

    @Test func typoSuggestions() {
        let names = ["STRIPE_KEY", "GITHUB_TOKEN", "OPENAI_API_KEY"]
        #expect(KeyNames.suggestion(for: "STRIEP_KEY", among: names) == "STRIPE_KEY")
        #expect(KeyNames.suggestion(for: "stripe_key", among: names) == "STRIPE_KEY")
        #expect(KeyNames.suggestion(for: "NOPE", among: names) == nil)
        #expect(KeyNames.unknown("NOPE", among: names, list: "rv keys") == "✕ No key called NOPE.\n> rv keys\n")
    }
}
