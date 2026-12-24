import Foundation
import RVHistory
import RVIsolation
import Synchronization
import Testing
@testable import RVCLI
@testable import RVSecrets

/// Fake keys in each provider's shape, built at run time so no file in
/// the repository holds a key-shaped literal.
enum FakeKeys {
    static let stripeTest = "sk_" + "test_" + String(repeating: "4eC39HqLyjWDarjtT1zdp7dc", count: 1)
    static let stripeLive = "sk_" + "live_" + String(repeating: "a1B2c3D4", count: 3)
    static let stripeRestricted = "rk_" + "test_" + String(repeating: "Z9y8X7w6", count: 3)
    static let anthropic = "sk-" + "ant-api03-" + String(repeating: "aB3_dE6-gH9", count: 8) + "AA"
    static let openAIProject = "sk-" + "proj-" + String(repeating: "Qw3rTy7_Ui9-", count: 4)
    static let openAILegacy = "sk-" + String(repeating: "a1b2c", count: 4) + "T3Blbk" + "FJ" + String(repeating: "Z9y8x", count: 4)
    static let github = "gh" + "p_" + String(repeating: "A1b2C3", count: 6)
    static let githubFine = "github_" + "pat_" + String(repeating: "A1b2C3d4E5_", count: 7) + "X1Y2Z"
    static let all = [stripeTest, stripeLive, stripeRestricted, anthropic, openAIProject, openAILegacy, github, githubFine]
}

@Suite("Key fingerprints")
struct KeyFingerprintTests {
    @Test(arguments: [
        (FakeKeys.stripeTest, "a Stripe test key", "STRIPE_SECRET_KEY"),
        (FakeKeys.stripeLive, "a Stripe live key", "STRIPE_SECRET_KEY"),
        (FakeKeys.stripeRestricted, "a Stripe restricted test key", "STRIPE_SECRET_KEY"),
        (FakeKeys.anthropic, "an Anthropic key", "ANTHROPIC_API_KEY"),
        (FakeKeys.openAIProject, "an OpenAI key", "OPENAI_API_KEY"),
        (FakeKeys.openAILegacy, "an OpenAI key", "OPENAI_API_KEY"),
        (FakeKeys.github, "a GitHub token", "GITHUB_TOKEN"),
        (FakeKeys.githubFine, "a GitHub token", "GITHUB_TOKEN"),
    ])
    func recognisesEachProvider(key: String, phrase: String, name: String) throws {
        let found = try #require(KeyFingerprint.recognise(key))
        #expect(found.phrase == phrase)
        #expect(found.provider.secretName == name)
        // Every name it picks carries rv's own defaults, so no flags are needed.
        #expect(KnownSecretDefaults.gateway(for: name) != nil)
    }

    @Test(arguments: [
        "", "sk_test_", "sk_test_short", "sk-ant-admin01-" + String(repeating: "x", count: 40),
        "gh" + "p_" + String(repeating: "a", count: 35), "hello world", "AKIA" + String(repeating: "B", count: 16),
        FakeKeys.stripeTest + " ", "sk-" + "proj-" + String(repeating: "a", count: 31),
    ])
    func refusesWhatItCannotTellApart(text: String) {
        #expect(KeyFingerprint.recognise(text) == nil)
    }

    @Test func findsKeysInsideALine() {
        let line = "const client = new Anthropic({ apiKey: \"\(FakeKeys.anthropic)\" }) // \(FakeKeys.github)"
        let found = KeyFingerprint.keys(in: line)
        #expect(found.map(\.value) == [FakeKeys.anthropic, FakeKeys.github])
        #expect(found.map(\.key.provider.id) == ["anthropic", "github"])
    }

    @Test func probesAreReadOnlyHTTPSCallsToTheProvidersOwnHost() throws {
        for provider in KeyFingerprint.providers {
            let probe = try #require(provider.probe)
            #expect(probe.url?.scheme == "https")
            let defaults = try #require(KnownSecretDefaults.gateway(for: provider.secretName))
            #expect(probe.host == URL(string: defaults.upstream)?.host)
        }
        let headers = KeyFingerprint.anthropic.probe!.headers(for: FoundKeyValue("k-123"))
        #expect(headers["x-api-key"] == "k-123")
        #expect(headers["anthropic-version"] == "2023-06-01")
        #expect(KeyFingerprint.stripe.probe!.headers(for: FoundKeyValue("k-123"))["Authorization"] == "Bearer k-123")
    }

    @Test func statusesReadAsAPersonWould() {
        #expect(KeyCheck.classify(status: 200) == .works(200))
        #expect(KeyCheck.classify(status: 401) == .rejected(401))
        #expect(KeyCheck.classify(status: 403) == .limited(403))
        #expect(KeyCheck.classify(status: 500) == .unsure(500))
        #expect(KeyCheck.works(200).label == "works (200)")
        #expect(KeyCheck.offline.label == "not checked (offline)")
    }

    @Test func linuxPicksWaylandThenX11AndOnlyWhenInstalled() {
        let all: (String) -> String? = { "/usr/bin/\($0)" }
        #expect(LinuxClipboardTool.pick(environment: ["WAYLAND_DISPLAY": "w-0", "DISPLAY": ":0"], find: all)
            == .wayland(paste: "/usr/bin/wl-paste", copy: "/usr/bin/wl-copy"))
        #expect(LinuxClipboardTool.pick(environment: ["DISPLAY": ":0"], find: all) == .x11(xclip: "/usr/bin/xclip"))
        #expect(LinuxClipboardTool.pick(environment: ["DISPLAY": ":0"], find: { _ in nil }) == nil)
        #expect(LinuxClipboardTool.pick(environment: [:], find: all) == nil)
    }
}

/// A clipboard in memory: what it holds, and whether rv wiped it.
final class FakeClipboard: Sendable {
    let contents: Mutex<String?>
    let wipes = Mutex(0)

    init(_ text: String?) { contents = Mutex(text) }

    var clipboard: KeepClipboard {
        KeepClipboard(
            read: { [self] in
                self.contents.withLock { $0.map { .value(FoundKeyValue($0)) } ?? .empty }
            },
            wipe: { [self] value in
                self.contents.withLock { text in
                    guard let held = text, Data(held.utf8) == value.bytes else { return false }
                    text = nil
                    self.wipes.withLock { $0 += 1 }
                    return true
                }
            })
    }
}

@Suite("rv keep")
struct KeepTests {
    func run(
        _ name: String? = nil, clipboard: FakeClipboard? = nil, stdin: String? = nil,
        fixture: SecretsCLIFixture, check: KeyCheck = .works(200), environment: [String: String] = [:],
        interactive: Bool = true, owner: KeepOwnerCheck = .approves
    ) async -> KeepRun.Outcome {
        let input: KeepRun.Input = clipboard.map { .clipboard($0.clipboard) } ?? .stdin({ stdin.map { Data($0.utf8) } })
        return await KeepRun.run(
            name: name, secrets: fixture.environment(), environment: environment, interactive: interactive,
            input: input, checker: .fixed(check), owner: owner)
    }

    func stored(_ fixture: SecretsCLIFixture, _ name: String) -> Data? {
        fixture.keychain.items.withLock { $0["\(SecretKeychain.service)/\(name)"] }
    }

    func expectNoValue(_ outcome: KeepRun.Outcome, _ fixture: SecretsCLIFixture) {
        for key in FakeKeys.all { #expect(outcome.text.contains(key) == false) }
        let file = (try? String(contentsOf: fixture.secretsFile, encoding: .utf8)) ?? ""
        for key in FakeKeys.all { #expect(file.contains(key) == false) }
    }

    @Test func copyKeepDone() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let clipboard = FakeClipboard(FakeKeys.stripeTest)
        let outcome = await run(clipboard: clipboard, fixture: fixture)
        #expect(outcome == KeepRun.Outcome(text: """
            ◆ rv a Stripe test key, from your clipboard
            ✓ Kept as STRIPE_SECRET_KEY · works (200) · clipboard wiped

            """, code: 0))
        #expect(stored(fixture, "STRIPE_SECRET_KEY") == Data(FakeKeys.stripeTest.utf8))
        #expect(clipboard.contents.withLock { $0 } == nil)
        // Kept as `rv secrets add STRIPE_SECRET_KEY` keeps it: read-only, to api.stripe.com.
        let secret = try #require(try SecretsRun.configuration(fixture.environment()).get().secret(named: "STRIPE_SECRET_KEY"))
        guard case .gateway(let binding) = secret.delivery else {
            Issue.record("not a gateway secret")
            return
        }
        #expect(binding.upstream.host == "api.stripe.com")
        #expect(binding.allow == [.preset(.readOnly)])
        #expect(secret.description == "kept by rv keep from your clipboard")
        expectNoValue(outcome, fixture)
    }

    @Test func pipedKeysComeFromStdinAndLeaveNoClipboardWords() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let outcome = await run(stdin: FakeKeys.anthropic + "\n", fixture: fixture, check: .offline)
        #expect(outcome.text == """
            ◆ rv an Anthropic key, from stdin
            ✓ Kept as ANTHROPIC_API_KEY · not checked (offline)

            """)
        #expect(outcome.code == 0)
    }

    @Test func aRejectedKeyIsNotKeptAndTheClipboardStays() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let clipboard = FakeClipboard(FakeKeys.openAIProject)
        let outcome = await run(clipboard: clipboard, fixture: fixture, check: .rejected(401))
        #expect(outcome.code == 1)
        #expect(outcome.text == """
            ◆ rv an OpenAI key, from your clipboard
            ✕ OpenAI turned it down (401) · nothing kept
            > Copy a fresh key, then: rv keys add

            """)
        #expect(stored(fixture, "OPENAI_API_KEY") == nil)
        #expect(clipboard.contents.withLock { $0 } == FakeKeys.openAIProject)
    }

    @Test func somethingCopiedSinceIsNeverWiped() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let clipboard = FakeClipboard(FakeKeys.github)
        let changing = KeepClipboard(
            read: clipboard.clipboard.read,
            wipe: { value in
                clipboard.contents.withLock { $0 = "something else" }
                return clipboard.clipboard.wipe(value)
            })
        let outcome = await KeepRun.run(
            name: nil, secrets: fixture.environment(), environment: [:], interactive: true,
            input: .clipboard(changing), checker: .fixed(.works(200)), owner: .approves)
        #expect(outcome.text.hasSuffix("✓ Kept as GITHUB_TOKEN · works (200) · clipboard changed since, left alone\n"))
        #expect(clipboard.contents.withLock { $0 } == "something else")
    }

    @Test func bareKeepNeverReplacesAKeptKey_namingItDoes() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        #expect(await run(clipboard: FakeClipboard(FakeKeys.stripeTest), fixture: fixture).code == 0)
        let again = await run(clipboard: FakeClipboard(FakeKeys.stripeLive), fixture: fixture)
        #expect(again == KeepRun.Outcome(text: """
            ◐ rv already keeps STRIPE_SECRET_KEY · nothing changed
            > Replace it: rv keys add STRIPE_SECRET_KEY

            """, code: 1))
        #expect(stored(fixture, "STRIPE_SECRET_KEY") == Data(FakeKeys.stripeTest.utf8))

        let named = await run("STRIPE_SECRET_KEY", clipboard: FakeClipboard(FakeKeys.stripeLive), fixture: fixture)
        #expect(named.text == """
            ◆ rv a Stripe live key, from your clipboard
            ✓ Kept as STRIPE_SECRET_KEY, replacing the old one · works (200) · clipboard wiped

            """)
        #expect(stored(fixture, "STRIPE_SECRET_KEY") == Data(FakeKeys.stripeLive.utf8))
    }

    @Test func aNameOfYourOwnGetsTheProvidersDefaults() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let outcome = await run("STRIPE_KEY", clipboard: FakeClipboard(FakeKeys.stripeTest), fixture: fixture)
        #expect(outcome.text.hasSuffix("✓ Kept as STRIPE_KEY · works (200) · clipboard wiped\n"))
        let secret = try #require(try SecretsRun.configuration(fixture.environment()).get().secret(named: "STRIPE_KEY"))
        guard case .gateway(let binding) = secret.delivery else {
            Issue.record("not a gateway secret")
            return
        }
        #expect(binding.upstream.host == "api.stripe.com")
    }

    @Test func aKeyForAnotherProviderIsRefused() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let outcome = await run("OPENAI_API_KEY", clipboard: FakeClipboard(FakeKeys.stripeTest), fixture: fixture)
        #expect(outcome == KeepRun.Outcome(
            text: "✕ That's a Stripe test key, but OPENAI_API_KEY sends to api.openai.com · nothing kept\n", code: 1))
        #expect(stored(fixture, "OPENAI_API_KEY") == nil)
    }

    @Test func unknownShapesAndNonKeysAreNotGuessed() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let unknown = await run(clipboard: FakeClipboard("zz-" + String(repeating: "q1w2", count: 8)), fixture: fixture)
        #expect(unknown == KeepRun.Outcome(text: """
            ✕ rv can't tell whose key this is · nothing kept
            > Name it: rv secrets add NAME

            """, code: 1))
        let words = await run(clipboard: FakeClipboard("meeting notes for tuesday"), fixture: fixture)
        #expect(words.text.hasPrefix("✕ Your clipboard has no key in it. Nothing kept.\n\n  Copy the key, then run:\n    rv keys add\n"))
        #expect(await run(clipboard: FakeClipboard(nil), fixture: fixture).text == KeepScreen.emptyClipboard)
        // A well-known name needs no fingerprint.
        let vercel = await run("VERCEL_TOKEN", clipboard: FakeClipboard("Vx" + String(repeating: "k9", count: 11)), fixture: fixture)
        #expect(vercel.text == """
            ◆ rv a key for VERCEL_TOKEN, from your clipboard
            ✓ Kept as VERCEL_TOKEN · clipboard wiped

            """)
    }

    @Test func agentsAndNonTerminalsAreRefusedBeforeAnythingIsRead() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let clipboard = FakeClipboard(FakeKeys.stripeTest)
        let agent = await run(clipboard: clipboard, fixture: fixture, environment: ["CLAUDECODE": "1"])
        #expect(agent.code == OwnerConfirmation.refusalExitCode)
        #expect(agent.text.hasPrefix("✕ rv keys add runs only in your own terminal, not inside "))
        let piped = await run(clipboard: clipboard, fixture: fixture, interactive: false)
        #expect(piped.text == "✕ rv keys add needs you at a terminal. Nothing was read or kept.\n")
        #expect(stored(fixture, "STRIPE_SECRET_KEY") == nil)
        #expect(clipboard.contents.withLock { $0 } == FakeKeys.stripeTest)
    }

    /// A new name loses nothing, so it keeps with no owner check. Replacing
    /// a kept key does check: the terminal gate is not proof of the owner
    /// (markers unset, a pty faked under `script`), Touch ID or the password decides.
    @Test func onlyReplacingAKeptKeyChecksTheOwner() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let asked = Mutex<[String]>([])
        let refusing = KeepOwnerCheck { summary in
            asked.withLock { $0.append(summary) }
            return .refused("rv: owner check refused")
        }
        let first = await run(clipboard: FakeClipboard(FakeKeys.stripeTest), fixture: fixture, owner: refusing)
        #expect(first.code == 0)
        #expect(asked.withLock { $0 }.isEmpty)
        #expect(stored(fixture, "STRIPE_SECRET_KEY") == Data(FakeKeys.stripeTest.utf8))

        let again = FakeClipboard(FakeKeys.stripeTest)
        let replace = await run("STRIPE_SECRET_KEY", clipboard: again, fixture: fixture, owner: refusing)
        #expect(replace.code == OwnerConfirmation.refusalExitCode)
        #expect(replace.text.hasSuffix("✕ rv: owner check refused · nothing kept\n"))
        #expect(asked.withLock { $0 } == ["replace your STRIPE_SECRET_KEY key"])
        #expect(again.contents.withLock { $0 } == FakeKeys.stripeTest)
    }

    /// The owner's yes to a replacement reaches the audit log with the swap.
    @Test func aReplacedKeySaysWhoApprovedIt() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        _ = await run(clipboard: FakeClipboard(FakeKeys.stripeTest), fixture: fixture)
        #expect(await run("STRIPE_SECRET_KEY", clipboard: FakeClipboard(FakeKeys.stripeTest), fixture: fixture).code == 0)
        let events = AuditLedger(configDirectory: fixture.directory).events(AuditFilter(kinds: ["config.changed"]))
        #expect(events.map(\.subject) == ["secrets", "secrets.value"])
        #expect(events.map { $0.detail["authorized_by"] ?? "" }
            == [ChangeAuthority.Unasked.keyCommand.rawValue, OwnerConfirmation.testAuthorization])
    }

    /// A key kept for another host (an Azure OpenAI gateway), whose shape rv
    /// does not know, is never sent to api.openai.com to be checked.
    @Test func theLiveCheckGoesOnlyWhereTheKeyIsSent() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        _ = try SecretsRun.set(
            name: "OPENAI_API_KEY", value: Data("old".utf8),
            definition: .gateway(upstream: "https://myorg.openai.azure.com", baseURLEnv: "OPENAI_BASE_URL", placeholderPrefix: ""),
            agents: [], description: nil, environment: fixture.environment()).get()
        let probed = Mutex<[String]>([])
        let checker = KeyChecker { probe, _ in
            probed.withLock { $0.append(probe.host) }
            return .works(200)
        }
        let outcome = await KeepRun.run(
            name: "OPENAI_API_KEY", secrets: fixture.environment(), environment: [:], interactive: true,
            input: .clipboard(FakeClipboard("azure" + String(repeating: "k9Q", count: 10)).clipboard), checker: checker,
            owner: .approves)
        #expect(outcome.text.hasSuffix("✓ Kept as OPENAI_API_KEY, replacing the old one · clipboard wiped\n"))
        #expect(probed.withLock { $0.isEmpty })
    }
}

extension KeepOwnerCheck {
    /// Tests: the owner approved.
    static let approves = KeepOwnerCheck { _ in .approved(.test) }
}
