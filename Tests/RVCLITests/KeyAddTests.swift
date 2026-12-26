import Foundation
import RVIsolation
import RVTheme
import Synchronization
import Testing
@testable import RVCLI
@testable import RVSecrets

/// `rv keys add` and `rv keys rotate`: copy the key, then add it, as the
/// page Chris approved on 22 Dec 2026 draws them.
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

        func next() -> KeyArrival {
            state.withLock { state in
                guard state.next.isEmpty == false else { return .ended }
                if let copied = state.next.removeFirst() {
                    state.held = copied
                    state.stamp += 1
                }
                return .quiet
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
        answers: [Int] = [], fields: [String?] = [], approves: Bool = true, directory: URL? = nil, boxes: [String] = []
    ) async -> Ran {
        let log = Log()
        let left = Mutex(answers)
        let typed = Mutex(fields)
        let shown = Mutex("")
        var steps = InkSteps(palette: colorOffPalette, animate: false, write: { line in shown.withLock { $0 += line } })
        let status = await KeyAddRun.run(
            request, secrets: fixture.environment(), directory: directory ?? fixture.directory, home: fixture.directory, steps: &steps,
            seams: KeyAddRun.Seams(
                clipboard: copies.clipboard,
                open: { url in log.opened.withLock { $0.append(url.absoluteString) }; return true },
                checker: KeyChecker { probe, _ in log.probed.withLock { $0.append(probe.host) }; return check },
                confirm: { summary in
                    log.approvals.withLock { $0.append(summary) }
                    if approves == false { throw CancellationError() }
                    return .test
                },
                ask: { choice in
                    log.questions.withLock { $0.append(choice.question) }
                    return left.withLock { $0.isEmpty ? 0 : $0.removeFirst() }
                },
                field: { field in
                    log.questions.withLock { $0.append(field.question) }
                    guard let answer = typed.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) else { return nil }
                    #expect(field.refuses(answer) == nil, "\(field.question) \(answer)")
                    return answer
                },
                next: { copies.next() }, boxes: { boxes }))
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
        #expect(ran.text.contains("  ✓ A Stripe test key ending \(FakeKeys.stripeTest.suffix(4))\n  ✓ Stripe says it works\n  ✓ In \(SecretsPlace.store), clipboard wiped\n"), "\(ran.text)")
        #expect(ran.log.opened.withLock { $0 } == [])
        #expect(ran.log.approvals.withLock { $0 } == [], "a new key takes no Touch ID")
        #expect(ran.log.probed.withLock { $0 } == ["api.stripe.com"])
        #expect(stored(fixture, "STRIPE_SECRET_KEY") == FakeKeys.stripeTest)
        #expect(copies.state.withLock { $0.held } == nil)
        #expect(ran.text.contains(FakeKeys.stripeTest) == false)
        #expect(ran.text.contains("""

              Agents can read customers, payments and balances.
              They can't move money or change anything.

              > rv keys stripe allow refunds   let them do more

            """), "\(ran.text)")
        let fact = KeyFacts.load(fixture.directory).items["STRIPE_SECRET_KEY"]
        #expect(fact?.answer == .works)
        #expect(fact?.ending == String(FakeKeys.stripeTest.suffix(4)))
    }

    @Test func aNamedServiceOpensItsPageAndWaits() async throws {
        let fixture = try SecretsCLIFixture()
        let copies = Copies("some old text", then: [nil, "a sentence that was copied", FakeKeys.github, FakeKeys.stripeTest])
        let ran = await run(.init(word: "stripe"), copies, fixture: fixture)
        #expect(ran.status == 0)
        #expect(ran.log.opened.withLock { $0 } == ["https://dashboard.stripe.com/test/apikeys"])
        #expect(ran.text.contains("  Opened dashboard.stripe.com/test/apikeys\n"), "\(ran.text)")
        #expect(ran.text.contains("That's a GitHub token. Still waiting for Stripe's"))
        #expect(ran.text.contains("  ✓ A Stripe test key ending "))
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

    @Test func aKeyRvCantPlaceGetsThreeQuestions() async throws {
        let fixture = try SecretsCLIFixture()
        let ran = await run(.init(), Copies("acme-7c1e93ab81c2e04d7c5b"), fixture: fixture, fields: ["acme", "api.acme.com"])
        #expect(ran.status == 0)
        #expect(ran.text.contains("  ✓ A key ending 7c5b  rv can't tell whose\n"), "\(ran.text)")
        #expect(ran.log.questions.withLock { $0.map { $0.trimmingCharacters(in: .whitespaces) } } == ["Whose is it?", "Where is it used?", "Agents may"])
        #expect(ran.text.contains("  ✓ In \(SecretsPlace.store) as ACME_API_KEY, clipboard wiped\n  ▲ Not checked  rv has no way to ask Acme\n"), "\(ran.text)")
        #expect(ran.text.contains("  > rv keys acme   open it"), "\(ran.text)")
        #expect(ran.log.probed.withLock { $0 } == [], "a key goes to no site rv was not told of")
        let kept = try #require(definition(fixture, "ACME_API_KEY"))
        #expect(kept.agents == nil)
        guard case .gateway(let binding) = kept.delivery else { return #expect(Bool(false), "no gateway") }
        #expect(binding.upstream.absoluteString == "https://api.acme.com")
        #expect(binding.baseURLEnv == "ACME_BASE_URL")
        #expect(binding.allow == [.preset(.readOnly)])
    }

    @Test func anUnknownKeyCanSendButNeverDelete() async throws {
        let fixture = try SecretsCLIFixture()
        let ran = await run(.init(word: "acme"), Copies("acme-7c1e93ab81c2e04d7c5b"), fixture: fixture, answers: [1], fields: ["api.acme.com"])
        #expect(ran.status == 0)
        #expect(ran.text.contains("  Agents can read and send.\n  They can't replace or delete anything.\n"), "\(ran.text)")
        let delivery = try #require(definition(fixture, "ACME_API_KEY")?.delivery)
        let allow = try #require(KeyReach.rules(delivery))
        #expect(GatewayAllowance.admits(allow, method: "POST", path: "/v1/things"))
        #expect(GatewayAllowance.admits(allow, method: "DELETE", path: "/v1/things") == false)
    }

    @Test func leavingAQuestionKeepsNothing() async throws {
        let fixture = try SecretsCLIFixture()
        let copies = Copies("acme-7c1e93ab81c2e04d7c5b")
        let ran = await run(.init(), copies, fixture: fixture, fields: ["acme", nil])
        #expect(ran.status == 1)
        #expect(ran.text.contains("Nothing kept."))
        #expect(definition(fixture, "ACME_API_KEY") == nil)
        #expect(copies.state.withLock { $0.held } != nil)
    }

    @Test(arguments: [
        ("api.acme.com", true), ("https://api.acme.com/v1", true), ("http://api.acme.com", false), ("localhost", false),
        ("127.0.0.1", false), ("api.acme.com?x=1", false), ("me@acme.com", false), ("*.acme.com", false), ("printer.local", false),
    ])
    func onlyASiteOnTheWebIsTaken(typed: String, taken: Bool) {
        #expect((KeyAddQuestions.upstream(typed) != nil) == taken)
    }

    @Test func theSameKeyAgainChangesNothing() async throws {
        let fixture = try SecretsCLIFixture()
        _ = await run(.init(), Copies(FakeKeys.stripeTest), fixture: fixture)
        let copies = Copies(FakeKeys.stripeTest)
        let ran = await run(.init(), copies, fixture: fixture)
        #expect(ran.status == 0)
        #expect(ran.text == "\n  ✓ rv already keeps this Stripe key\n  Nothing changed. Clipboard wiped.\n", "\(ran.text)")
        #expect(ran.log.approvals.withLock { $0 } == [])
        #expect(ran.log.questions.withLock { $0 } == [])
    }

    @Test func aTypoIsAskedAbout() async throws {
        let fixture = try SecretsCLIFixture()
        let ran = await run(.init(word: "strpie"), Copies(FakeKeys.stripeTest), fixture: fixture)
        #expect(ran.log.questions.withLock { $0 } == ["Did you mean Stripe?"])
        #expect(stored(fixture, "STRIPE_SECRET_KEY") == FakeKeys.stripeTest)
    }

    @Test func aProviderThatIsOfflineLeavesItUnchecked() async throws {
        let fixture = try SecretsCLIFixture()
        let ran = await run(.init(), Copies(FakeKeys.github), fixture: fixture, check: .offline)
        #expect(ran.text.contains("  ▲ Not checked, GitHub is offline\n  ✓ In \(SecretsPlace.store), clipboard wiped\n  rv checks it on its first call.\n"), "\(ran.text)")
        #expect(KeyFacts.load(fixture.directory).items["GITHUB_TOKEN"]?.answer == .notChecked)
    }

    @Test func aSupabaseProjectKeyGoesToItsOwnProject() async throws {
        let fixture = try SecretsCLIFixture()
        let claims = Data(#"{"iss":"supabase","ref":"abcdefghijklmnopqrst","role":"service_role"}"#.utf8).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        let ran = await run(.init(), Copies("eyJhbGciOiJIUzI1NiJ9.\(claims).c2lnbmF0dXJl"), fixture: fixture)
        #expect(ran.status == 0, "\(ran.text)")
        #expect(ran.log.questions.withLock { $0.count } == 1, "the key says which project it is for")
        guard case .gateway(let binding)? = definition(fixture, "SUPABASE_SERVICE_ROLE_KEY")?.delivery else {
            return #expect(Bool(false), "no gateway")
        }
        #expect(binding.upstream.host == "abcdefghijklmnopqrst.supabase.co")
        #expect(binding.baseURLEnv == "SUPABASE_URL")
        #expect(ran.text.contains("Agents can read your project's tables."), "\(ran.text)")
    }

    @Test(arguments: ["linear", "notion", "sentry", "slack", "twilio", "sendgrid", "elevenlabs", "supabase"])
    func everyServiceInTheBookHasASite(id: String) throws {
        let service = try #require(KeyBook.find(id))
        #expect(KeyAddRun.gateway(service, name: service.usualName) != nil)
    }

    @Test func aNameTypedInFullIsKeptForThePersonOnly() async throws {
        let fixture = try SecretsCLIFixture()
        let ran = await run(.init(word: "ACME_API_KEY"), Copies("acme-7c1e93ab81c2e04d55"), fixture: fixture, fields: [""])
        #expect(ran.status == 0)
        #expect(definition(fixture, "ACME_API_KEY")?.agents == ["owner"], "enter means only you")
        #expect(ran.log.probed.withLock { $0 } == [], "a key goes to no site rv was not told of")
        #expect(ran.text.contains("Only you use it."))
    }

    @Test func nothingCopiedAndNoServiceWaitsForAKey() async throws {
        let fixture = try SecretsCLIFixture()
        let ran = await run(.init(), Copies("https://example.com", then: [nil, FakeKeys.stripeTest]), fixture: fixture)
        #expect(ran.status == 0)
        #expect(ran.text.contains("Copy a key, or paste it here\n    esc to stop\n"), "\(ran.text)")
        #expect(stored(fixture, "STRIPE_SECRET_KEY") == FakeKeys.stripeTest)
        let never = await run(.init(), Copies(nil), fixture: fixture)
        #expect(never.status == 1)
        #expect(never.text.contains("No key yet. Nothing changed."))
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
        #expect(ran.text.contains("  ● claude in shop has it from the next run  it asked just now\n"), "\(ran.text)")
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
        #expect(ran.text.contains("  ✓ \(OwnerAuthWording.short)\n  ✓ Swapped in \(SecretsPlace.store), clipboard wiped\n"))
        #expect(ran.text.contains("  ● Running agents use it from their next call\n"))
        #expect(ran.text.contains("Remember to delete the old key at Stripe."))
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

    // MARK: AWS

    static let awsID = "AK" + "IA" + "IOSFODNN7EXAMPLE"
    static let awsSecret = "wJalrXUtnFEMI/K7MDENG" + "/bPxRfiCYEXAMPLEKEY"

    @Test func anAWSKeyIsTwoHalvesAndSignsForOnePart() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let copies = Copies(Self.awsID, then: [nil, Self.awsSecret])
        let ran = await run(.init(word: "aws"), copies, fixture: fixture, answers: [0, 0], fields: ["eu-west-1"])
        #expect(ran.status == 0, "\(ran.text)")
        #expect(ran.text.contains("An AWS access key ID ending MPLE"), "\(ran.text)")
        #expect(ran.text.contains("Its secret key  ending EKEY") || ran.text.contains("Its secret key ending EKEY"), "\(ran.text)")
        #expect(ran.text.contains("Agents can read your S3 buckets."), "\(ran.text)")
        #expect(ran.text.contains(Self.awsSecret) == false)
        #expect(copies.state.withLock { $0.held } == nil)
        let kept = try #require(definition(fixture, "AWS_SECRET_ACCESS_KEY"))
        guard case .awsSigV4(let binding) = kept.delivery else { Issue.record("not signed by the gateway"); return }
        #expect(binding.upstream.absoluteString == "https://s3.eu-west-1.amazonaws.com")
        #expect(binding.allow == [.preset(.readOnly)])
        #expect(kept.gatewayOnly)
        let value = try #require(stored(fixture, "AWS_SECRET_ACCESS_KEY").flatMap { SecretValue($0) })
        #expect(kept.credentialParts(value)?.count == 2)
    }

    @Test func halfAnAWSKeyIsNotKept() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let ran = await run(.init(word: "aws"), Copies(Self.awsID, then: [nil, "not a secret"]), fixture: fixture)
        #expect(ran.status == 1)
        #expect(ran.text.contains("Only one half, so nothing is kept."), "\(ran.text)")
        let secretFirst = await run(.init(word: "aws"), Copies(nil, then: [Self.awsSecret]), fixture: fixture)
        #expect(secretFirst.text.contains("rv needs the access key ID first"), "\(secretFirst.text)")
        #expect(definition(fixture, "AWS_SECRET_ACCESS_KEY") == nil)
    }

    @Test(arguments: [("us-east-1", true), ("us-gov-west-1", true), ("us east", false), ("evil.com/", false), ("us-east-", false)])
    func onlyARegionIsARegion(_ text: String, _ good: Bool) {
        #expect(KeyAddAWS.isRegion(text) == good)
    }
}
