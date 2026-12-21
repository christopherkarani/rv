import Foundation
import RVIsolation
import RVTheme
import Synchronization
import Testing
@testable import RVCLI

/// `rv keys add` and `rv keys rotate`: copy the key, then add it, as the
/// page Chris approved on 21 Dec 2026 draws them.
@Suite("rv keys add")
struct KeyAddTests {
    /// The clipboard over time: `copies` land one at a time, one each time
    /// rv waits. `nil` is a wait in which nothing was copied.
    final class Copies: Sendable {
        struct State { var held: String?; var stamp = 0; var next: [String?] }
        let state: Mutex<State>
        init(_ held: String?, then next: [String?] = []) { state = Mutex(State(held: held, next: next)) }

        var clipboard: KeepClipboard {
            KeepClipboard(
                read: { self.state.withLock { $0.held.map { .value(FoundKeyValue($0)) } ?? .empty } },
                wipe: { value in
                    self.state.withLock { state in
                        guard let held = state.held, Data(held.utf8) == value.bytes else { return false }
                        state.held = nil
                        return true
                    }
                },
                stamp: { self.state.withLock { $0.stamp } })
        }

        func wait() -> Bool {
            state.withLock { state in
                guard state.next.isEmpty == false else { return false }
                if let copied = state.next.removeFirst() {
                    state.held = copied
                    state.stamp += 1
                }
                return true
            }
        }
    }

    /// What the run did outside the terminal.
    final class Log: Sendable {
        let opened = Mutex<[String]>([])
        let questions = Mutex<[String]>([])
        let approvals = Mutex<[String]>([])
        let probed = Mutex<[String]>([])
    }

    struct Ran { var text: String; var status: Int32; var log: Log }

    func run(
        _ request: KeyAddRun.Request, _ copies: Copies, fixture: SecretsCLIFixture, check: KeyCheck = .works(200),
        answers: [Int] = [], approves: Bool = true, directory: URL? = nil, boxes: [String] = []
    ) async -> Ran {
        let log = Log()
        let left = Mutex(answers)
        let shown = Mutex("")
        var steps = InkSteps(palette: colorOffPalette, animate: false, write: { line in shown.withLock { $0 += line } })
        let status = await KeyAddRun.run(
            request, secrets: fixture.environment(), directory: directory ?? fixture.directory, home: fixture.directory, steps: &steps, width: 100,
            seams: KeyAddRun.Seams(
                clipboard: copies.clipboard,
                open: { url in log.opened.withLock { $0.append(url.absoluteString) }; return true },
                checker: KeyChecker { probe, _ in log.probed.withLock { $0.append(probe.host) }; return check },
                owner: KeepOwnerCheck { summary in
                    log.approvals.withLock { $0.append(summary) }
                    return approves ? nil : "no"
                },
                ask: { choice in
                    log.questions.withLock { $0.append(choice.question) }
                    return left.withLock { $0.isEmpty ? 0 : $0.removeFirst() }
                },
                pause: { copies.wait() }, boxes: { boxes }))
        // A slow machine shows a time after a step; the words are what is checked.
        let text = shown.withLock { $0 }.replacingOccurrences(of: #" \[[0-9.]+s\]"#, with: "", options: .regularExpression)
        return Ran(text: text, status: status, log: log)
    }

    func stored(_ fixture: SecretsCLIFixture, _ name: String) -> String? {
        fixture.keychain.items.withLock { $0["\(SecretKeychain.service)/\(name)"] }.map { String(decoding: $0, as: UTF8.self) }
    }

    func definition(_ fixture: SecretsCLIFixture, _ name: String) -> SecretDefinition? {
        (try? SecretsRun.configuration(fixture.environment()).get())?.secret(named: name)
    }

    // MARK: Add

    @Test func aCopiedKeySaysWhoseItIs() async throws {
        let fixture = try SecretsCLIFixture()
        let copies = Copies(FakeKeys.stripeTest)
        let ran = await run(.init(), copies, fixture: fixture)
        #expect(ran.status == 0)
        #expect(ran.text.contains("  ✓ A Stripe test key\n  ✓ Stripe says it works\n  ✓ In Keychain, clipboard wiped\n"), "\(ran.text)")
        #expect(ran.log.opened.withLock { $0 } == [])
        #expect(ran.log.approvals.withLock { $0 } == [], "a new key takes no Touch ID")
        #expect(ran.log.probed.withLock { $0 } == ["api.stripe.com"])
        #expect(stored(fixture, "STRIPE_SECRET_KEY") == FakeKeys.stripeTest)
        #expect(copies.state.withLock { $0.held } == nil)
        #expect(ran.text.contains(FakeKeys.stripeTest) == false)
    }

    @Test func aNamedServiceOpensItsPageAndWaits() async throws {
        let fixture = try SecretsCLIFixture()
        let copies = Copies("some old text", then: [nil, "a sentence that was copied", FakeKeys.github, FakeKeys.stripeTest])
        let ran = await run(.init(word: "stripe"), copies, fixture: fixture)
        #expect(ran.status == 0)
        #expect(ran.log.opened.withLock { $0 } == ["https://dashboard.stripe.com/test/apikeys"])
        #expect(ran.text.contains("  Opened dashboard.stripe.com/test/apikeys\n"), "\(ran.text)")
        #expect(ran.text.contains("That's a GitHub token. Still waiting for Stripe's"))
        #expect(ran.text.contains("  ✓ You copied a Stripe test key\n"))
        #expect(stored(fixture, "GITHUB_TOKEN") == nil)
        #expect(stored(fixture, "STRIPE_SECRET_KEY") == FakeKeys.stripeTest)
    }

    @Test func aKeyTheProviderTurnsDownIsNotKept() async throws {
        let fixture = try SecretsCLIFixture()
        let copies = Copies(FakeKeys.stripeTest)
        let ran = await run(.init(), copies, fixture: fixture, check: .rejected(401))
        #expect(ran.status == 1)
        #expect(ran.text.contains("Stripe turned it down. Nothing kept."))
        #expect(stored(fixture, "STRIPE_SECRET_KEY") == nil)
        #expect(copies.state.withLock { $0.held } == FakeKeys.stripeTest, "a key rv did not keep stays on the clipboard")
    }

    @Test func aLiveKeyNeverTakesTheTestKeysPlace() async throws {
        let fixture = try SecretsCLIFixture()
        _ = await run(.init(), Copies(FakeKeys.stripeTest), fixture: fixture)
        let ran = await run(.init(word: "stripe"), Copies(FakeKeys.stripeLive), fixture: fixture)
        #expect(ran.status == 0)
        #expect(stored(fixture, "STRIPE_SECRET_KEY") == FakeKeys.stripeTest)
        #expect(stored(fixture, "STRIPE_SECRET_KEY__live") == FakeKeys.stripeLive)
        #expect(definition(fixture, "STRIPE_SECRET_KEY__live")?.agents == ["owner"], "agents never start with a live key")
        #expect(definition(fixture, "STRIPE_SECRET_KEY")?.agents == nil)
        #expect(ran.text.contains("Only you use a live key."))
        #expect(ran.text.contains("rv keys stripe live"))
    }

    @Test func aKeyWithNoMarkIsAskedAbout() async throws {
        let fixture = try SecretsCLIFixture()
        let value = "Xq4" + String(repeating: "aB3dE6gH9k", count: 4)
        let ran = await run(.init(word: "cloudflare"), Copies(value), fixture: fixture)
        #expect(ran.log.questions.withLock { $0 } == ["Use what you copied as your Cloudflare key?"])
        #expect(ran.status == 0)
        #expect(stored(fixture, "CLOUDFLARE_API_TOKEN") == value)
        let other = try SecretsCLIFixture()
        let no = await run(.init(word: "cloudflare"), Copies(value), fixture: other, answers: [1])
        #expect(no.status == 1)
        #expect(no.text.contains("No key yet. Nothing changed."))
        #expect(stored(other, "CLOUDFLARE_API_TOKEN") == nil)
    }

    @Test func aNameTypedInFullIsKeptForThePersonOnly() async throws {
        let fixture = try SecretsCLIFixture()
        let ran = await run(.init(word: "ACME_API_KEY"), Copies("acme-7c1e93ab81c2e04d55"), fixture: fixture)
        #expect(ran.status == 0)
        #expect(definition(fixture, "ACME_API_KEY")?.agents == ["owner"], "rv can't say where it may go, so no agent gets it")
        #expect(ran.log.probed.withLock { $0 } == [], "a key goes to no site rv was not told of")
        #expect(ran.text.contains("Only you can use it"))
    }

    @Test func nothingCopiedAndNoServiceSaysWhatToType() async throws {
        let fixture = try SecretsCLIFixture()
        let ran = await run(.init(), Copies("https://example.com"), fixture: fixture)
        #expect(ran.status == 1)
        #expect(ran.text.contains("The clipboard has no key rv knows"))
        #expect(ran.text.contains("rv keys add stripe"))
        let unknown = await run(.init(word: "nonsuch"), Copies(nil), fixture: fixture)
        #expect(unknown.status == 1)
        #expect(unknown.text.contains("rv doesn't know nonsuch"))
    }

    @Test func theAgentThatAskedIsToldItIsHere() async throws {
        let fixture = try SecretsCLIFixture()
        let config = fixture.environment().configDirectory
        let shop = fixture.directory.appendingPathComponent("shop")
        try FileManager.default.createDirectory(at: shop, withIntermediateDirectories: true)
        try Data("# @defaultSensitive=true\n# ---\nSTRIPE_SECRET_KEY=\n".utf8).write(to: shop.appendingPathComponent(".env.schema"))
        KeyProjects.update(config) { projects in
            var project = KeyProjects.Project(seen: Date())
            project.asks = [.init(name: "STRIPE_SECRET_KEY", agent: "claude", why: "to run the webhook test", time: Date())]
            projects.projects[shop.path] = project
        }
        let ran = await run(.init(word: "stripe"), Copies(FakeKeys.stripeTest), fixture: fixture, directory: shop)
        #expect(ran.text.contains("  ✓ claude has it now  no restart\n"), "\(ran.text)")
        #expect(ran.text.contains("shop has every key it lists"))
        #expect(KeyProjects.load(config)?.projects[shop.path]?.asks.isEmpty == true)
    }

    // MARK: Rotate

    @Test func rotateSwapsTheValueAfterTouchID() async throws {
        let fixture = try SecretsCLIFixture()
        _ = await run(.init(), Copies(FakeKeys.stripeTest), fixture: fixture)
        let before = definition(fixture, "STRIPE_SECRET_KEY")
        let new = "sk_" + "test_" + String(repeating: "N3wK3yV4", count: 3)
        let ran = await run(.init(word: "stripe", rotate: true), Copies(nil, then: [new]), fixture: fixture)
        #expect(ran.status == 0)
        #expect(ran.text.contains("  ✓ You copied a new Stripe test key\n"), "\(ran.text)")
        #expect(ran.text.contains("Touch ID, swapped in Keychain"))
        #expect(ran.text.contains("use it from the next call") || ran.text.contains("Agents use it from their next call"))
        #expect(ran.text.contains("Remember to delete the old key in Stripe."))
        #expect(ran.log.approvals.withLock { $0.count } == 1)
        #expect(stored(fixture, "STRIPE_SECRET_KEY") == new)
        #expect(definition(fixture, "STRIPE_SECRET_KEY") == before, "only the value changes")
    }

    @Test func aRefusedTouchIDKeepsTheOldKey() async throws {
        let fixture = try SecretsCLIFixture()
        _ = await run(.init(), Copies(FakeKeys.stripeTest), fixture: fixture)
        let new = "sk_" + "test_" + String(repeating: "N3wK3yV4", count: 3)
        let ran = await run(.init(word: "stripe", rotate: true), Copies(nil, then: [new]), fixture: fixture, approves: false)
        #expect(ran.status == OwnerConfirmation.refusalExitCode)
        #expect(ran.text.contains("Not approved. Nothing changed."))
        #expect(stored(fixture, "STRIPE_SECRET_KEY") == FakeKeys.stripeTest)
    }

    @Test func rotatingAKeyRvDoesNotKeepSaysToAddIt() async throws {
        let fixture = try SecretsCLIFixture()
        let ran = await run(.init(word: "resend", rotate: true), Copies(nil), fixture: fixture)
        #expect(ran.status == 1)
        #expect(ran.text.contains("rv keeps no Resend key yet"))
        #expect(ran.log.opened.withLock { $0 } == [])
    }

    @Test func addingAKeptKeyAsksBeforeItReplaces() async throws {
        let fixture = try SecretsCLIFixture()
        _ = await run(.init(), Copies(FakeKeys.stripeTest), fixture: fixture)
        let ran = await run(.init(), Copies(FakeKeys.stripeRestricted), fixture: fixture, answers: [1])
        #expect(ran.log.questions.withLock { $0 } == ["Replace the Stripe key rv keeps?"])
        #expect(ran.status == 0)
        #expect(ran.text.contains("Nothing changed."))
        #expect(stored(fixture, "STRIPE_SECRET_KEY") == FakeKeys.stripeTest)
    }
}
