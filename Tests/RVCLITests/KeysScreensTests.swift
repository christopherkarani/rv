import Foundation
import RVHistory
import RVIsolation
import RVTheme
import Testing
@testable import RVCLI
@testable import RVSecrets

/// `rv keys`, `rv keys` inside a project and `rv keys stripe`, as the page
/// Chris approved on 21 Dec 2026 draws them.
@Suite("rv keys screens")
struct KeysScreensTests {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
    /// Monday 21 Dec 2026, 20:00 UTC.
    static let now = Date(timeIntervalSince1970: 1_797_883_200)
    static let hour: TimeInterval = 3_600

    static func key(_ name: String, _ host: String, allow: [String] = [], agents: [String]? = nil) -> SecretDefinition {
        SecretDefinition(
            name: name, agents: agents, source: .keychain(service: SecretKeychain.service, account: name),
            delivery: .gateway(SecretGatewayBinding(
                upstream: URL(string: "https://\(host)")!, baseURLEnv: "\(name)_BASE_URL",
                allow: allow.map { GatewayAllowance($0)! })))
    }

    static func staged(_ name: String, _ runtime: String, _ agent: String) -> AuditEvent {
        AuditEvent(
            time: now.addingTimeInterval(-20 * 86_400), kind: .secretUse, decision: .info, subject: name, runtime: runtime,
            agent: agent, source: "secret-broker", detail: ["event": "staged"])
    }

    static func call(
        _ name: String, _ runtime: String, ago: TimeInterval, status: Int? = 200, refused rule: String? = nil
    ) -> AuditEvent {
        let parts = (rule ?? "GET /").split(separator: " ").map(String.init)
        var detail = ["event": "request", "method": parts[0], "path": "/s/\(name)\(parts[1])"]
        if let status { detail["upstreamStatus"] = String(status) }
        if rule != nil { detail["refusal"] = "outsideAllowRules" }
        return AuditEvent(
            time: now.addingTimeInterval(-ago), kind: .secretUse, decision: rule == nil ? .allowed : .denied, subject: name,
            runtime: runtime, source: "secret-gateway", detail: detail)
    }

    static func board(
        _ secrets: [SecretDefinition], _ events: [AuditEvent], projects: [KeysBoard.Project] = []
    ) -> KeysBoard.Board {
        var board = KeysBoard.board(
            secrets, report: KeysGlance.report(secrets, events: events, now: now),
            use: KeyUse.read(secrets, events: events, now: now, calendar: calendar), projects: projects, now: now, calendar: calendar)
        if board.place != nil { board.place = "in Keychain" }
        return board
    }

    static let plain = Ink(colorOffPalette)

    // MARK: Anywhere

    @Test func theLoginsAreOneRowAService() {
        let secrets = [
            Self.key("RV_GIT_GITHUB", "github.com"), Self.key("RV_GH_GITHUB", "api.github.com"),
            Self.key("GITHUB_TOKEN", "api.github.com"), Self.key("OPENROUTER_API_KEY", "openrouter.ai"),
            Self.key("RV_CODEX_ACCESS_TOKEN", "chatgpt.com"), Self.key("ZAI_API_KEY", "api.z.ai"),
        ]
        let events = [
            Self.call("RV_GIT_GITHUB", "r", ago: 30 * Self.hour), Self.call("OPENROUTER_API_KEY", "r", ago: 50 * Self.hour),
            Self.call("RV_CODEX_ACCESS_TOKEN", "r", ago: 12 * 86_400),
        ]
        let project = KeysBoard.Project(name: "shop", ready: 4, total: 5, missing: ["Resend"])
        let text = KeysBoard.lines(Self.board(secrets, events, projects: [project]), ink: Self.plain).joined(separator: "\n")
        #expect(text == """
            ◆ rv keys · 4 logins · in Keychain

              ● GitHub        git, gh and the API   yesterday
              ● OpenRouter                          Saturday
              ● ChatGPT       Codex sign-in         9 Dec
              ○ Z.ai                                not tried yet

              Projects
              ▲ shop          4 of 5 ready · Resend missing

              > rv keys find   look for keys lying around this Mac
            """)
    }

    @Test func aKeyThatWasTurnedDownSaysWhatToType() {
        let secrets = [Self.key("STRIPE_SECRET_KEY", "api.stripe.com"), Self.key("ACME_KEY", "api.acme.com")]
        let board = Self.board(secrets, [
            Self.call("STRIPE_SECRET_KEY", "r", ago: 60, status: 401), Self.call("ACME_KEY", "r", ago: 60, status: 401),
        ])
        #expect(board.needs == [
            .init(id: "stripe", title: "Stripe", note: "", why: "Stripe turned it down", next: "rv keys rotate stripe"),
            .init(id: "acme_key", title: "ACME_KEY", note: "", why: "ACME_KEY turned it down", next: "rv keys rotate ACME_KEY"),
        ])
        #expect(board.services.isEmpty)
    }

    @Test func nothingKeptSaysHowToStart() {
        let text = KeysBoard.lines(Self.board([], []), ink: Self.plain).joined(separator: "\n")
        #expect(text == """
            ◆ rv keys · none yet

              > rv keys add   copy a key first, or say whose: rv keys add stripe
              > rv keys find   look for keys lying around this Mac
            """)
    }

    // MARK: Inside a project

    static let schema = """
        # @defaultSensitive=true
        # ---

        OPENROUTER_API_KEY=
        # @sensitive
        GITHUB_TOKEN=
        CLOUDFLARE_API_TOKEN=
        STRIPE_SECRET_KEY=
        # Sends the receipt email.
        RESEND_API_KEY=
        # @sensitive=false
        PORT=3000
        """

    static func project() throws -> ProjectKeys {
        ProjectKeys(root: URL(fileURLWithPath: "/Users/chris/shop"), keys: try VarlockSchema.listed(schema).get())
    }

    @Test func aProjectShowsItsKeysAndTheMissingOne() throws {
        let secrets = [
            Self.key("OPENROUTER_API_KEY", "openrouter.ai"), Self.key("GITHUB_TOKEN", "api.github.com"),
            Self.key("CLOUDFLARE_API_TOKEN", "api.cloudflare.com"), Self.key("STRIPE_SECRET_KEY", "api.stripe.com"),
            Self.key("STRIPE_SECRET_KEY__live", "api.stripe.com", agents: ["owner"]),
        ]
        let events = [
            Self.staged("OPENROUTER_API_KEY", "c", "claude"), Self.staged("GITHUB_TOKEN", "x", "codex"),
            Self.call("OPENROUTER_API_KEY", "c", ago: 120), Self.call("GITHUB_TOKEN", "x", ago: Self.hour),
            Self.call("CLOUDFLARE_API_TOKEN", "c", ago: 3 * Self.hour), Self.call("STRIPE_SECRET_KEY", "c", ago: 5),
        ]
        var noted = KeyProjects.Project(seen: Self.now)
        noted.asks = [.init(
            name: "RESEND_API_KEY", agent: "claude", why: "to send the receipt email", time: Self.now.addingTimeInterval(-240))]
        let project = try Self.project()
        #expect(project.keys.map(\.name).contains("PORT") == false)
        let screen = ProjectKeysScreen.screen(
            project, secrets: secrets, report: KeysGlance.report(secrets, events: events, now: Self.now),
            use: KeyUse.read(secrets, events: events, now: Self.now, calendar: Self.calendar), noted: noted, now: Self.now,
            calendar: Self.calendar)
        #expect(ProjectKeysScreen.lines(screen, ink: Self.plain).joined(separator: "\n") == """
            ◆ rv keys · shop · 4 of 5 ready

              ● OpenRouter   OPENROUTER_API_KEY           claude · 2m ago
              ● GitHub       GITHUB_TOKEN                 codex · 1h ago
              ● Cloudflare   CLOUDFLARE_API_TOKEN         claude · 3h ago
              ● Stripe       STRIPE_SECRET_KEY    test    claude · just now
              ○                                   live    only you
              ▲ Resend       RESEND_API_KEY               missing
                claude asked 4m ago, to send the receipt email

              > rv keys add resend   opens resend.com, then copy
            """)
        let more = ProjectKeysScreen.screen(
            project, secrets: secrets + [Self.key("ZAI_API_KEY", "api.z.ai")], report: KeysGlance.report([], events: [], now: Self.now),
            use: KeyUse(), noted: nil, now: Self.now, calendar: Self.calendar)
        #expect(ProjectKeysScreen.lines(more, ink: Self.plain).joined(separator: "\n").contains("\n  Your other keys\n  ○ Z.ai"))
    }

    @Test func aKeyStillInTheEnvFileWorksButIsOpen() throws {
        let screen = ProjectKeysScreen.screen(
            ProjectKeys(root: URL(fileURLWithPath: "/w/shop"), keys: [VarlockListedKey(name: "RESEND_API_KEY")]), secrets: [],
            report: KeysGlance.report([], events: [], now: Self.now), use: KeyUse(), noted: nil, inFiles: ["RESEND_API_KEY"],
            now: Self.now)
        #expect(screen.ready == 1)
        #expect(screen.rows.map(\.who) == ["only in .env, open to read"])
        #expect(screen.next?.command == "rv keys find")
    }

    /// The list is found from any folder inside the project, and a project
    /// without one never picks up its neighbour's.
    @Test func theListIsTheProjectsOwn() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rv-keys-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let deep = home.appendingPathComponent("shop/src/app"), other = home.appendingPathComponent("shop/vendor/lib")
        for folder in [deep, other.appendingPathComponent(".git"), home.appendingPathComponent("shop/.git")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Self.schema.write(to: home.appendingPathComponent("shop/.env.schema"), atomically: true, encoding: .utf8)
        try "OPENAI_API_KEY=".write(to: home.appendingPathComponent(".env.schema"), atomically: true, encoding: .utf8)
        guard case .found(let project) = ProjectKeys.find(from: deep, home: home) else { Issue.record("not found"); return }
        #expect(project.name == "shop")
        #expect(project.keys.count == 5)
        #expect(ProjectKeys.find(from: other, home: home) == .none)
        #expect(ProjectKeys.find(from: home, home: home) == .none)
    }

    // MARK: One key

    static func stripePage(endings: Bool) -> String {
        let secrets = [
            key("STRIPE_SECRET_KEY", "api.stripe.com", allow: ["read-only"]),
            key("STRIPE_SECRET_KEY__live", "api.stripe.com", allow: ["read-only"], agents: ["owner"]),
        ]
        var events = [staged("STRIPE_SECRET_KEY", "c", "claude"), staged("STRIPE_SECRET_KEY", "x", "codex")]
        events += (0..<29).map { call("STRIPE_SECRET_KEY", "c", ago: 120 + Double($0)) }
        events += (0..<7).map { call("STRIPE_SECRET_KEY", "x", ago: 86_400 + Double($0)) }
        events += (0..<2).map { call("STRIPE_SECRET_KEY", "c", ago: 150 + Double($0), status: nil, refused: "POST /v1/refunds") }
        var facts = KeyFacts()
        let added = now.addingTimeInterval(-18 * 86_400)
        facts.items["STRIPE_SECRET_KEY"] = .init(added: added, ending: "p7dc")
        facts.items["STRIPE_SECRET_KEY__live"] = .init(added: added, ending: "c3D4")
        return KeyPage.lines(
            .init(
                service: KeyBook.service(named: "STRIPE_SECRET_KEY"), secrets: secrets,
                use: KeyUse.read(secrets, events: events, now: now, calendar: calendar), facts: facts, endings: endings,
                users: KeyUsers(projects: ["shop", "landing"], servers: ["stripe"])),
            ink: plain, now: now, calendar: calendar).joined(separator: "\n")
    }

    @Test func oneKeysPageSaysWhatItCanDoAndWhatWasRefused() {
        #expect(Self.stripePage(endings: true) == """
            ◆ rv keys · Stripe · worked 2m ago

              Test       …p7dc · added 3 Dec · agents use this one
              Live       …c3D4 · added 3 Dec · only you
              Can        read customers, payments and balances
              Can't      move money or change anything
              Goes to    api.stripe.com and nowhere else
              Used       38 calls this week · claude 31 · codex 7
              Needed by  shop, landing · the stripe MCP server

              2 refused today  claude tried to make a refund
              > rv keys stripe allow refunds  test key only

              > rv keys rotate stripe   swap it, running agents keep going
              > rv keys remove stripe   take it off this Mac
            """)
    }

    /// An agent, a pipe or a log never sees any part of a value.
    @Test func thePrintedPageHasNoEndings() {
        let text = Self.stripePage(endings: false)
        #expect(text.contains("p7dc") == false)
        #expect(text.contains("c3D4") == false)
        #expect(text.contains("  Test       added 3 Dec · agents use this one"))
    }

    @Test func onlyAKeyThatWorkedIsGreen() {
        let secrets = [Self.key("RESEND_API_KEY", "api.resend.com"), Self.key("GROQ_API_KEY", "api.groq.com"), Self.key("ZAI_API_KEY", "api.z.ai")]
        var facts = KeyFacts()
        facts.items["RESEND_API_KEY"] = .init(added: Self.now, asked: Self.now.addingTimeInterval(-120), answer: .works)
        facts.items["GROQ_API_KEY"] = .init(added: Self.now, asked: Self.now, answer: .rejected)
        facts.items["ZAI_API_KEY"] = .init(added: Self.now, asked: Self.now, answer: .notChecked)
        let board = KeysBoard.board(
            secrets, report: KeysGlance.report(secrets, events: [], now: Self.now), use: KeyUse(), facts: facts, now: Self.now,
            calendar: Self.calendar)
        #expect(board.services.map(\.when) == ["checked 2m ago", "not tried yet"])
        #expect(board.services.map(\.tried) == [true, false])
        #expect(board.needs.map(\.why) == ["Groq turned it down"])
    }

    @Test func aNameRvDoesNotKnowIsReadableAndFound() {
        let secrets = [Self.key("BRAVE_SEARCH_API_KEY", "api.search.brave.com"), Self.key("DATABASE_URL", "db.example.com")]
        #expect(secrets.map { KeyBook.service(named: $0.name).title } == ["Brave Search", "DATABASE_URL"])
        #expect(KeysWordsRun.kept("brave-search", in: secrets)?.secrets.map(\.name) == ["BRAVE_SEARCH_API_KEY"])
        #expect(KeysWordsRun.kept("BRAVE_SEARCH_API_KEY", in: secrets)?.secrets.count == 1)
        #expect(KeyBook.service(named: "BRAVE_SEARCH_API_KEY").typed == "brave-search")
        #expect(KeyBook.service(named: "DATABASE_URL").typed == "DATABASE_URL")
        #expect(KeyBook.service(named: "GITHUB_API_KEY").id != "github", "another name is not another of GitHub's")
        #expect(KeyBook.name(for: "acme") == "ACME_API_KEY")
        #expect(KeyBook.name(for: "Brave Search") == "BRAVE_SEARCH_API_KEY")
        #expect(KeyBook.name(for: "9lives") == nil)
    }

    @Test(arguments: [
        ("OPENAI_API_KEY", ["GET,POST /v1/**"], "run models", "delete anything or touch the account"),
        ("GITHUB_TOKEN", ["github-read"], "read repositories, issues and pull requests", "change or delete anything"),
        ("STRIPE_SECRET_KEY", ["read-only", "POST /v1/refunds/**"],
         "read customers, payments and balances and make a refund", "do anything else, like delete"),
        ("RESEND_API_KEY", ["GET,POST /**"], "read and send", "replace or delete anything"),
        ("ACME_KEY", [], "do anything the key can", nil),
    ] as [(String, [String], String, String?)])
    func theRulesReadAloud(name: String, allow: [String], can: String, cannot: String?) {
        let words = KeyReach.words(KeyBook.service(named: name), Self.key(name, "api.example.com", allow: allow).delivery)
        #expect(words == .init(can: can, cannot: cannot))
    }

    @Test func allowTakesAWordOrARule() {
        let stripe = KeyBook.service(named: "STRIPE_SECRET_KEY")
        #expect(KeyReach.rule(stripe, typed: "refunds")?.text == "POST /v1/refunds/**")
        #expect(KeyReach.rule(stripe, typed: "refund")?.text == "POST /v1/refunds/**")
        #expect(KeyReach.rule(stripe, typed: "POST /v1/x")?.text == "POST /v1/x")
        #expect(KeyReach.rule(stripe, typed: "everything") == nil)
        #expect(KeyReach.refusal(stripe, rule: "POST /v1/files").allow == "\"POST /v1/files\"")
        for (id, actions) in KeyReach.actions {
            #expect(KeyBook.find(id) != nil)
            for action in actions { #expect(GatewayAllowance(action.rule) != nil, "\(id) \(action.word)") }
        }
    }

    // MARK: Names

    @Test func theBookHasOneAnswerPerWordAndName() {
        var words = Set<String>(), names = Set<String>()
        for service in KeyBook.services {
            for word in Set([service.id, service.title.lowercased()] + service.words) {
                #expect(words.insert(word).inserted, "\(word) means two services")
            }
            for name in service.names { #expect(names.insert(name).inserted, "\(name) belongs to two services") }
            #expect(service.page == nil || service.url()?.scheme == "https")
        }
        #expect(KeyBook.find("Hugging Face")?.usualName == "HF_TOKEN")
        #expect(KeyBook.service(named: "STRIPE_SECRET_KEY__live").id == "stripe")
        #expect(KeyBook.find("strpe") == nil)
    }

    @Test func theWordsAfterAKey() {
        #expect(KeysWordsRun.ask([]) == .page)
        #expect(KeysWordsRun.ask(["allow", "refunds"]) == .permit("refunds"))
        #expect(KeysWordsRun.ask(["allow", "POST", "/v1/x"]) == .permit("POST /v1/x"))
        #expect(KeysWordsRun.ask(["live"]) == .live(true))
        #expect(KeysWordsRun.ask(["test"]) == .live(false))
        #expect(KeysWordsRun.ask(["allow"]) == nil)
        #expect(KeysWordsRun.ask(["burn"]) == nil)
    }

    @Test func whatRvRemembersOfAProjectComesBack() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rv-key-projects-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        KeyProjects.see(URL(fileURLWithPath: "/old"), folder, now: Self.now.addingTimeInterval(-100 * 86_400))
        KeyProjects.see(URL(fileURLWithPath: "/w/shop"), folder, now: Self.now)
        #expect(KeyProjects.update(folder) { $0.projects["/w/shop"]?.live = ["STRIPE_SECRET_KEY"] })
        #expect(KeyProjects.load(folder)?.projects.keys.sorted() == ["/w/shop"])
        #expect(KeyProjects.load(folder)?.projects["/w/shop"]?.live == ["STRIPE_SECRET_KEY"])
    }
}
