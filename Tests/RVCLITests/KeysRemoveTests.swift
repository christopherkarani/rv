import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVPolicy
import RVTheme
import Synchronization
import Testing
@testable import RVCLI
@testable import RVSecrets

/// `rv keys remove`, as the page Chris approved on 22 Dec 2026 draws it, and
/// the typo check `rv secrets remove` has.
@Suite("rv keys remove")
struct KeysRemoveTests {
    final class Log: Sendable {
        let questions = Mutex<[String]>([])
        let approvals = Mutex<[String]>([])
        let opened = Mutex<[String]>([])
    }

    struct Ran { var text: String; var stderr: String; var status: Int32; var log: Log }

    /// `answers`: what the person picks at each question; Yes when it runs out.
    func remove(
        _ word: String, _ fixture: SecretsCLIFixture, answers: [Int] = [], approves: Bool = true, gate: KeysGate = .open,
        around: KeyUsers.Around = .init(), watchesStore: Bool = true
    ) async throws -> Ran {
        let log = Log()
        let left = Mutex(answers)
        let shown = Mutex("")
        var steps = InkSteps(palette: colorOffPalette, animate: false, write: { line in shown.withLock { $0 += line } })
        let capture = CLIOutputCapture()
        let seams = KeysRemoveRun.Seams(
            gate: gate,
            ask: { choice in
                log.questions.withLock { $0.append(choice.line(selected: 0)) }
                return left.withLock { $0.isEmpty ? 0 : $0.removeFirst() }
            },
            confirm: { summary in
                log.approvals.withLock { $0.append(summary) }
                guard approves else { throw OwnerConfirmation.Refused("not approved") }
                return .test
            },
            open: { url in log.opened.withLock { $0.append(url.absoluteString) }; return true },
            around: around, watchesStore: watchesStore)
        let status = try await withCLIProcess(output: capture) {
            await KeysRemoveRun.run(word, secrets: fixture.environment(), steps: &steps, seams: seams)
        }
        return Ran(text: shown.withLock { $0 }, stderr: capture.stderr, status: status, log: log)
    }

    func fixture() throws -> SecretsCLIFixture {
        let fixture = try SecretsCLIFixture()
        try SecretsEditTests.seed(fixture.environment())
        return fixture
    }

    func keep(_ name: String, _ value: String, _ fixture: SecretsCLIFixture, host: String = "https://api.stripe.com") throws {
        _ = try SecretsRun.set(
            name: name, value: Data(value.utf8),
            definition: .gateway(upstream: host, baseURLEnv: "\(name)_BASE_URL", placeholderPrefix: "", allow: [.preset(.readOnly)]),
            agents: [], description: nil, environment: fixture.environment()).get()
    }

    func defined(_ fixture: SecretsCLIFixture) throws -> [String] {
        try SecretsRun.configuration(fixture.environment()).get().secrets.map(\.name)
    }

    func item(_ fixture: SecretsCLIFixture, _ account: String) -> String? {
        fixture.keychain.items.withLock { $0["\(SecretKeychain.service)/\(account)"] }.map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: GitHub is one login

    @Test func gitHubGoesAsOneLogin() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        _ = try LoginRun.connect(
            provider: "github", value: Data(FakeKeys.github.utf8), origin: "pasted", environment: environment).get()
        _ = try BoxGitSecret.ensure(environment: environment).get()
        #expect(try defined(fixture) == ["GITHUB_TOKEN", "RV_GIT_GITHUB", "RV_GH_GITHUB"])
        for word in ["GITHUB_TOKEN", "RV_GIT_GITHUB"] {
            let pick = try #require(KeysRemoveRun.pick(word, in: SecretsRun.configuration(environment).get().secrets))
            #expect(pick.secrets.count == 3, "\(word) takes the names that read the same login with it")
        }
        let ran = try await remove("github", fixture)
        #expect(ran.status == 0)
        #expect(ran.text == """

              GitHub login ending \(FakeKeys.github.suffix(4))
              ▲ git, gh and the API in every box use it
              Your own git and gh on this Mac keep working.

              ✓ \(OwnerAuthWording.short)
              ✓ Gone from this Mac, all three uses

              > rv keys add github   put one back

            """, "\(ran.text)")
        #expect(try defined(fixture) == [])
        #expect(fixture.keychain.items.withLock { $0.isEmpty })
        #expect(ran.log.opened.withLock { $0 } == [], "gh on this Mac may use the same login")
        #expect(BoxGitHubPickup.isDeclined(configDirectory: fixture.directory), "the next box does not take it from gh again")
    }

    // MARK: Test and live

    @Test func aTestKeyGoesAloneUnlessYouSayTheLiveOneToo() async throws {
        for (answer, left) in [(0, ["STRIPE_SECRET_KEY__live"]), (1, [])] {
            let fixture = try SecretsCLIFixture()
            defer { fixture.tearDown() }
            try keep("STRIPE_SECRET_KEY", FakeKeys.stripeTest, fixture)
            try keep("STRIPE_SECRET_KEY__live", "live-value-with-enough-length", fixture)
            KeyProjects.update(fixture.directory) { $0.projects["/work/shop"] = { var it = KeyProjects.Project(seen: Date()); it.live = ["STRIPE_SECRET_KEY"]; return it }() }
            let ran = try await remove("stripe", fixture, answers: [answer, 1])
            #expect(ran.status == 0)
            #expect(ran.text.contains("  Stripe, test key ending \(FakeKeys.stripeTest.suffix(4))\n"), "\(ran.text)")
            #expect(ran.log.questions.withLock { $0 } == [
                "  Remove it?  Yes  the live one too · no", "    Open Stripe's key page?  Yes  no",
            ])
            #expect(ran.log.approvals.withLock { $0 } == ["remove your Stripe key"])
            #expect(try defined(fixture) == left)
            #expect(KeyProjects.live(in: "/work/shop", fixture.directory) == (answer == 0 ? ["STRIPE_SECRET_KEY"] : []))
        }
    }

    @Test func itOffersThePageWhereTheKeyStillWorks() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        try keep("STRIPE_SECRET_KEY", FakeKeys.stripeTest, fixture)
        let ran = try await remove("stripe", fixture)
        #expect(ran.text.contains("  ▲ It still works at Stripe until you delete it there\n  ✓ Opened Stripe's key page\n"), "\(ran.text)")
        #expect(ran.text.hasSuffix("\n  > rv keys add stripe   put one back\n"))
        #expect(ran.log.opened.withLock { $0 } == ["https://dashboard.stripe.com/test/apikeys"])
    }

    // MARK: Who uses it

    @Test func itSaysWhoUsesItBeforeItAsks() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        try keep("STRIPE_SECRET_KEY", FakeKeys.stripeTest, fixture)
        let shop = fixture.directory.appendingPathComponent("shop"), landing = fixture.directory.appendingPathComponent("landing")
        for folder in [shop, landing] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "STRIPE_SECRET_KEY=\n".write(to: folder.appendingPathComponent(".env.schema"), atomically: true, encoding: .utf8)
            KeyProjects.see(folder, fixture.directory)
        }
        for (event, runtime) in [("staged", "r1"), ("request", "r1")] {
            _ = AuditLog.append(
                AuditEvent(
                    time: Date(), kind: .secretUse, decision: event == "request" ? .allowed : .info, subject: "STRIPE_SECRET_KEY",
                    runtime: runtime, agent: event == "staged" ? "claude" : nil, source: "gateway", detail: ["event": event]),
                configDirectory: fixture.directory)
        }
        let around = KeyUsers.Around(
            openBoxes: [shop.path], servers: [("stripe", ["STRIPE_SECRET_KEY"]), ("wax", ["OTHER"])])
        let ran = try await remove("stripe", fixture, answers: [0, 1], around: around)
        #expect(ran.text.contains("""
              ▲ claude is using it now  in shop
              ▲ landing and shop list it
              ▲ the stripe MCP server needs it

              ✓ \(OwnerAuthWording.short)
              ✓ Gone from this Mac. claude loses it at its next call.
            """), "\(ran.text)")
        // Where nothing watches the store, rv does not claim a cut-off.
        try keep("STRIPE_SECRET_KEY", FakeKeys.stripeTest, fixture)
        let slow = try await remove("stripe", fixture, answers: [0, 1], around: around, watchesStore: false)
        #expect(slow.text.contains("✓ Gone from this Mac. Agents already running keep it until they stop.\n"))
    }

    @Test func anAgentsOnlyLoginSaysItWillAskAgain() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        try keep("GEMINI_API_KEY", "gemini-fake-value-long-enough", fixture, host: "https://generativelanguage.googleapis.com")
        let ran = try await remove("gemini", fixture, answers: [1])
        #expect(ran.text.contains("▲ rv agy will ask you to sign in again"), "\(ran.text)")
        #expect(ran.text.hasSuffix("  Nothing changed.\n"))
        #expect(try defined(fixture) == ["GEMINI_API_KEY"])
    }

    @Test func aKeyKeptElsewhereSaysItsValueStays() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        var configuration = try SecretsRun.configuration(fixture.environment()).get()
        configuration.secrets[1].source = .onePassword(reference: "op://x/y/z")
        _ = try configuration.write(configDirectory: fixture.directory).get()
        let ran = try await remove("OPEN_KEY", fixture)
        #expect(ran.text.contains("Its value stays at op://x/y/z; rv no longer uses it."), "\(ran.text)")
    }

    // MARK: Nothing happens without the owner

    @Test func theRemovalIsAuthorizedByTheOwner() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        let before = AuditLedger(configDirectory: fixture.directory).events(AuditFilter()).count
        #expect(try await remove("GITHUB_TOKEN", fixture).status == 0)
        let added = AuditLedger(configDirectory: fixture.directory).events(AuditFilter()).dropFirst(before)
        #expect(added.isEmpty == false)
        #expect(added.allSatisfy { $0.detail["authorized_by"] == OwnerConfirmation.testAuthorization }, "\(added)")
    }

    @Test func aNoOrARefusalOrAnAgentRemovesNothing() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        #expect(try await remove("github", fixture, answers: [1]).text.hasSuffix("  Nothing changed.\n"))
        let refused = try await remove("github", fixture, approves: false)
        #expect(refused.status == OwnerConfirmation.refusalExitCode)
        #expect(refused.text.hasSuffix("  ✕ Not approved. Nothing changed.\n"))
        for gate in [KeysGate.noTerminal, .agent(.claude)] {
            let ran = try await remove("github", fixture, gate: gate)
            #expect(ran.status == OwnerConfirmation.refusalExitCode)
            #expect(ran.log.questions.withLock { $0 } == [])
            #expect(ran.log.approvals.withLock { $0 } == [])
            #expect(ran.stderr.hasPrefix("✕ rv keys remove "))
        }
        #expect(try defined(fixture) == ["GITHUB_TOKEN", "OPEN_KEY", "ENV_KEY"])
        #expect(item(fixture, "GITHUB_TOKEN") == "ghp_fake_edit")
    }

    @Test func aTypoAsksAtTheTerminalAndSaysElsewhere() async throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        let asked = try await remove("githb", fixture)
        #expect(asked.log.questions.withLock { $0.first } == "  Did you mean GitHub?  Yes  no")
        #expect(try defined(fixture) == ["OPEN_KEY", "ENV_KEY"])
        let piped = try await remove("OPEN_KYE", fixture, gate: .noTerminal)
        #expect(piped.status == KeyNames.notFoundExitCode)
        #expect(piped.stderr.contains("✕ rv keeps no key called OPEN_KYE. Did you mean OPEN_KEY?"))
        #expect(try defined(fixture) == ["OPEN_KEY", "ENV_KEY"])
        #expect(try await remove("nope", fixture).stderr.contains("rv keeps no key called nope\n"))
    }

    // MARK: The word

    @Test func everyWordForItIsTheSameCommand() throws {
        for word in ["remove", "forget", "rm", "delete"] {
            let parsed = try Keys.parseAsRoot([word, "stripe"])
            #expect((parsed as? KeysRemove)?.name == "stripe", "\(word)")
        }
    }

    @Test func noNameOffATerminalListsTheCommands() throws {
        let fixture = try fixture()
        defer { fixture.tearDown() }
        let error = KeysRemoveRun.nameMissing(try SecretsRun.configuration(fixture.environment()).get().secrets)
        #expect(error.what == "Name the key to remove.")
        #expect(error.examples.first == "rv keys remove github")
        #expect(KeysRemoveRun.nameMissing([]).examples == ["rv keys"])
    }

    @Test func whatRunningAgentsDo_byDeliveryAndSource() {
        let gateway = SecretDelivery.gateway(SecretGatewayBinding(
            upstream: URL(string: "https://api.acme.com")!, baseURLEnv: "ACME_BASE_URL"))
        let own = SecretDefinition(name: "A", source: KeysRemoveRun.ownSource("A"), delivery: gateway)
        let vault = SecretDefinition(name: "B", source: .onePassword(reference: "op://x/y/z"), delivery: gateway)
        let env = SecretDefinition(name: "C", source: KeysRemoveRun.ownSource("C"), delivery: .environment)
        #expect(KeysRemoveRun.runningAgents(own, watchesStore: true) == .loseItOnNextCall)
        #expect(KeysRemoveRun.runningAgents(own, watchesStore: false) == .keepItUntilTheyStop)
        #expect(KeysRemoveRun.runningAgents(vault, watchesStore: true) == .keepItUntilTheyStop)
        #expect(KeysRemoveRun.runningAgents(env, watchesStore: true) == .keepItUntilTheyStop)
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
        #expect(try KeysRemoveRun.kept(fixture.environment()).get().isEmpty == false)
        try Data("{ not json".utf8).write(to: fixture.directory.appendingPathComponent(SecretsConfiguration.fileName))
        guard case .failure(let failure) = KeysRemoveRun.kept(fixture.environment()) else {
            Issue.record("expected the configuration error")
            return
        }
        #expect(failure.message.hasPrefix("rv keys remove: "))
        #expect(failure.exitCode != 0)
    }
}
