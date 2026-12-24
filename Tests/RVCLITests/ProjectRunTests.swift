import Foundation
import RVIsolation
import RVTheme
import Synchronization
import Testing
@testable import RVCLI
@testable import RVSecrets

/// `rv run` with no flags, `.env.schema` writing and `rv keys find`, as the
/// page Chris approved on 21 Dec 2026 draws them.
@Suite("rv run in a project")
struct ProjectRunTests {
    final class Log: Sendable {
        let said = Mutex<[String]>([])
        let became = Mutex<[String: String]?>(nil)
        let standIns = Mutex<[String]?>(nil)
        let asked = Mutex<[String]>([])
    }

    static let list = "# @defaultSensitive=true\n# ---\nSTRIPE_SECRET_KEY=\nOPENAI_API_KEY=\n"

    func shop(_ fixture: SecretsCLIFixture, schema: String? = list, files: [String: String] = [:]) throws -> URL {
        let shop = fixture.directory.appendingPathComponent("home/shop", isDirectory: true)
        try FileManager.default.createDirectory(at: shop.appendingPathComponent(".git"), withIntermediateDirectories: true)
        if let schema { try Data(schema.utf8).write(to: shop.appendingPathComponent(".env.schema")) }
        for (name, text) in files { try Data(text.utf8).write(to: shop.appendingPathComponent(name)) }
        return shop
    }

    func keep(_ fixture: SecretsCLIFixture, _ name: String, _ value: String) throws {
        let kept = try SecretsRun.configuration(fixture.environment()).get().secrets
        let target = KeyAddRun.target(value, service: KeyBook.service(named: name), named: name, kept: kept)
        let agents = KeyPair.isLive(name) ? ["owner"] : target.agents
        _ = try SecretsRun.set(
            name: name, value: Data(value.utf8), definition: target.definition, agents: agents, description: nil,
            environment: fixture.environment()).get()
    }

    func run(
        _ caller: ProjectRun.Caller, _ fixture: SecretsCLIFixture, in directory: URL, answer: Int = 0,
        environment: [String: String] = ["PATH": "/usr/bin:/bin", "KEEP": "me"]
    ) -> (Result<Int32, SecretRunRefusal>, Log) {
        let log = Log()
        let result = ProjectRun.run(
            ["env", "x"], secrets: fixture.environment(), environment: environment, directory: directory,
            home: fixture.directory.appendingPathComponent("home"), ink: Ink(colorOffPalette),
            seams: ProjectRun.Seams(
                caller: caller, say: { line in log.said.withLock { $0.append(line) } },
                ask: { choice in log.asked.withLock { $0.append(choice.question) }; return answer },
                become: { _, _, environment in log.became.withLock { $0 = environment }; return .spawnFailed("test") },
                standIns: { names, _ in log.standIns.withLock { $0 = names }; return .success(0) }))
        return (result, log)
    }

    @Test func aPersonGetsRealValues() throws {
        let fixture = try SecretsCLIFixture()
        let shop = try shop(fixture)
        try keep(fixture, "STRIPE_SECRET_KEY", FakeKeys.stripeTest)
        try keep(fixture, "OPENAI_API_KEY", FakeKeys.openAIProject)
        let (_, log) = run(.person, fixture, in: shop.appendingPathComponent(".git"))
        let environment = try #require(log.became.withLock { $0 })
        #expect(environment["STRIPE_SECRET_KEY"] == FakeKeys.stripeTest)
        #expect(environment["OPENAI_API_KEY"] == FakeKeys.openAIProject)
        #expect(environment["KEEP"] == "me")
        #expect(log.said.withLock { $0 } == ["  ✓ 2 keys for shop  real values, Stripe is test"])
        #expect(log.standIns.withLock { $0 } == nil)
    }

    @Test func anAgentGetsStandInsAndNeverARealValue() throws {
        let fixture = try SecretsCLIFixture()
        let shop = try shop(
            fixture, schema: Self.list + "DATABASE_URL=\n", files: ["package.json": #"{"dependencies":{"stripe":"^17"}}"#])
        try keep(fixture, "STRIPE_SECRET_KEY", FakeKeys.stripeTest)
        try keep(fixture, "OPENAI_API_KEY", FakeKeys.openAIProject)
        try keep(fixture, "DATABASE_URL", "postgres-real-secret-1")
        let (result, log) = run(.agent, fixture, in: shop)
        #expect(result == .success(0))
        #expect(log.standIns.withLock { $0 } == ["STRIPE_SECRET_KEY", "OPENAI_API_KEY"])
        #expect(log.became.withLock { $0 } == nil)
        let said = log.said.withLock { $0 }
        #expect(said.first == "  ✓ 2 keys for shop  stand-ins, rv adds the real ones")
        #expect(said.contains("  ▲ DATABASE_URL is only yours, so this runs without it"), "\(said)")
        #expect(said.contains("  ▲ Stripe's own library goes around rv, so its calls will fail here"))
    }

    @Test func theLiveKeyIsUsedOnlyInTheProjectItWasAllowedIn() throws {
        let fixture = try SecretsCLIFixture()
        let shop = try shop(fixture, schema: "# @defaultSensitive=true\n# ---\nSTRIPE_SECRET_KEY=\n")
        try keep(fixture, "STRIPE_SECRET_KEY", FakeKeys.stripeTest)
        try keep(fixture, "STRIPE_SECRET_KEY__live", FakeKeys.stripeLive)
        let (_, before) = run(.person, fixture, in: shop)
        #expect(before.became.withLock { $0?["STRIPE_SECRET_KEY"] } == FakeKeys.stripeTest)
        KeyProjects.update(fixture.directory) { $0.projects[shop.path]?.live = ["STRIPE_SECRET_KEY"] }
        let (_, after) = run(.person, fixture, in: shop)
        #expect(after.became.withLock { $0?["STRIPE_SECRET_KEY"] } == FakeKeys.stripeLive)
        #expect(after.said.withLock { $0 } == ["  ✓ 1 key for shop  real values, Stripe is live"])
    }

    @Test func aMissingKeySaysWhatToTypeUnlessItIsInEnv() throws {
        let fixture = try SecretsCLIFixture()
        let shop = try shop(fixture, files: [".env": "OPENAI_API_KEY=\(FakeKeys.openAIProject)\n"])
        let (_, log) = run(.person, fixture, in: shop)
        #expect(log.said.withLock { $0 } == ["  ▲ Stripe is missing", "    > rv keys add stripe"])
        #expect(log.became.withLock { $0 } != nil, "the app starts either way")
    }

    @Test func anAgentsRunWithoutAKeyTellsThePersonOnceADay() throws {
        let fixture = try SecretsCLIFixture()
        let shop = try shop(fixture)
        let told = Mutex<[String]>([])
        for _ in 0..<2 {
            _ = ProjectRun.run(
                ["env", "x"], secrets: fixture.environment(), environment: ["PATH": "/usr/bin:/bin"], directory: shop,
                home: fixture.directory.appendingPathComponent("home"), ink: Ink(colorOffPalette),
                seams: ProjectRun.Seams(
                    caller: .agent, agent: "codex", notify: { text in told.withLock { $0.append(text) } }, say: { _ in }, ask: { _ in 0 },
                    become: { _, _, _ in .spawnFailed("test") }, standIns: { _, _ in .success(0) }))
        }
        #expect(told.withLock { $0 } == ["codex in shop needs your Stripe key. Add it: rv keys add stripe"])
        #expect(KeyProjects.load(fixture.directory)?.projects[shop.path]?.asks.map(\.name).contains("OPENAI_API_KEY") == true)
    }

    @Test func aProjectWithNoListIsOfferedOneOnce() throws {
        let fixture = try SecretsCLIFixture()
        let env = "PORT=3000\nSTRIPE_SECRET_KEY=\(FakeKeys.stripeTest)\n"
        let shop = try shop(fixture, schema: nil, files: [".env": env])
        let (refused, no) = run(.person, fixture, in: shop, answer: 1)
        #expect(refused == .failure(.noList))
        #expect(no.asked.withLock { $0 } == ["Write the names to .env.schema?"])
        let (_, again) = run(.person, fixture, in: shop)
        #expect(again.asked.withLock { $0 } == [], "asked once")
        KeyProjects.update(fixture.directory) { $0.projects[shop.path]?.noList = false }
        let (_, yes) = run(.person, fixture, in: shop)
        #expect(yes.became.withLock { $0 } != nil)
        let written = try String(contentsOf: shop.appendingPathComponent(".env.schema"), encoding: .utf8)
        #expect(written.contains("STRIPE_SECRET_KEY=\n"))
        #expect(written.contains(FakeKeys.stripeTest) == false)
        #expect(written.contains("PORT") == false)
        #expect(try VarlockSchema.listed(written).get().map(\.name) == ["STRIPE_SECRET_KEY"])
        #expect(try String(contentsOf: shop.appendingPathComponent(".env"), encoding: .utf8) == env)
    }

    @Test func anAgentIsNeverAsked() throws {
        let fixture = try SecretsCLIFixture()
        let shop = try shop(fixture, schema: nil, files: [".env": "STRIPE_SECRET_KEY=\(FakeKeys.stripeTest)\n"])
        let (result, log) = run(.agent, fixture, in: shop)
        #expect(result == .failure(.noList))
        #expect(log.asked.withLock { $0 } == [])
    }

    @Test func anyDoubtIsAnAgent() {
        #expect(ProjectRun.caller(interactive: true, marked: false, agentAbove: false) == .person)
        #expect(ProjectRun.caller(interactive: false, marked: false, agentAbove: false) == .agent)
        #expect(ProjectRun.caller(interactive: true, marked: true, agentAbove: false) == .agent)
        #expect(ProjectRun.caller(interactive: true, marked: false, agentAbove: true) == .agent)
    }
}

@Suite("rv keys find")
struct KeyFindTests {
    struct Mac {
        var fixture: SecretsCLIFixture
        var home: URL
        var shop: URL
        var env: String
        var zshrc: String
    }

    func mac() throws -> Mac {
        let fixture = try SecretsCLIFixture()
        let home = fixture.directory.appendingPathComponent("home", isDirectory: true)
        let shop = home.appendingPathComponent("code/shop", isDirectory: true)
        try FileManager.default.createDirectory(at: shop.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let env = "PORT=3000\nSTRIPE_SECRET_KEY=\"\(FakeKeys.stripeLive)\" # payments\nGITHUB_TOKEN=\(FakeKeys.github)\n"
        let zshrc = "alias ll='ls -l'\nexport OPENAI_API_KEY=\(FakeKeys.openAIProject)\n"
        try Data(env.utf8).write(to: shop.appendingPathComponent(".env"))
        try Data(zshrc.utf8).write(to: home.appendingPathComponent(".zshrc"))
        return Mac(fixture: fixture, home: home, shop: shop, env: env, zshrc: zshrc)
    }

    func run(_ mac: Mac, clean: Bool = false, answers: [Int] = []) -> (text: String, code: Int32, asked: [String]) {
        let shown = Mutex(""), asked = Mutex<[String]>([]), left = Mutex(answers)
        var steps = InkSteps(palette: colorOffPalette, animate: false, write: { line in shown.withLock { $0 += line } })
        let code = KeyFindRun.run(
            clean: clean, secrets: mac.fixture.environment(), steps: &steps, width: 80,
            seams: KeyFindRun.Seams(
                scan: {
                    let (roots, partial) = KeyFind.projects(home: mac.home, here: mac.home, seen: [])
                    return KeyFind.scan(
                        home: mac.home, roots: roots, partial: partial, shellFiles: [mac.home.appendingPathComponent(".zshrc")], entries: [])
                },
                ask: { choice in
                    asked.withLock { $0.append(choice.question) }
                    return left.withLock { $0.isEmpty ? 0 : $0.removeFirst() }
                }))
        let text = shown.withLock { $0 }.replacingOccurrences(of: #" \[[0-9.]+s\]"#, with: "", options: .regularExpression)
        return (text, code, asked.withLock { $0 })
    }

    func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    @Test func itFindsKeepsAndChangesNothing() throws {
        let mac = try mac()
        let ran = run(mac)
        #expect(ran.code == 0)
        #expect(ran.text.contains("  ▲ 3 keys any agent on this Mac could read"), "\(ran.text)")
        #expect(ran.text.contains("    shop/.env               Stripe live · GitHub"))
        #expect(ran.text.contains("    ~/.zshrc                OpenAI"))
        #expect(ran.asked == ["Keep all 3?"])
        #expect(ran.text.contains("  ✓ 3 kept  your files are unchanged and still work"))
        #expect(ran.text.contains("rv keys find --clean"))
        #expect(try text(mac.shop.appendingPathComponent(".env")) == mac.env)
        #expect(try text(mac.home.appendingPathComponent(".zshrc")) == mac.zshrc)
        let kept = try SecretsRun.configuration(mac.fixture.environment()).get()
        #expect(kept.secret(named: "STRIPE_SECRET_KEY__live")?.agents == ["owner"], "a live key is never an agent's to start with")
        #expect(kept.secret(named: "OPENAI_API_KEY") != nil)
        for key in FakeKeys.all { #expect(ran.text.contains(key) == false) }
        #expect(run(mac).text.contains("No new keys lying around"))
    }

    @Test func letMePickKeepsOnlyThose() throws {
        let mac = try mac()
        let ran = run(mac, answers: [1, 1, 0, 1])
        #expect(ran.asked.count == 4)
        #expect(ran.text.contains("  ✓ 1 kept"))
        #expect(try SecretsRun.configuration(mac.fixture.environment()).get().secrets.map(\.name) == ["GITHUB_TOKEN"])
    }

    @Test func noKeepsNothing() throws {
        let mac = try mac()
        #expect(run(mac, answers: [2]).text.contains("Nothing changed."))
        #expect(try SecretsRun.configuration(mac.fixture.environment()).get().secrets.isEmpty)
    }

    @Test func cleanEmptiesTheFilesAndUndoPutsThemBack() throws {
        let mac = try mac()
        _ = run(mac)
        let ran = run(mac, clean: true)
        #expect(ran.asked == ["Take 3 kept values out of those 2 files?"], "\(ran.text)")
        #expect(ran.text.contains("  ✓ 3 values out"))
        let env = mac.shop.appendingPathComponent(".env"), zshrc = mac.home.appendingPathComponent(".zshrc")
        #expect(try text(env) == "PORT=3000\nSTRIPE_SECRET_KEY=\"\" # payments\nGITHUB_TOKEN=\n")
        #expect(try text(zshrc) == "alias ll='ls -l'\n# OPENAI_API_KEY is in rv now (rv keys); rv undo puts it back\n")
        let record = try text(KeyClean.url(mac.fixture.directory))
        for key in FakeKeys.all { #expect(record.contains(key) == false, "the record never holds a value") }

        let clean = try #require(KeyFindRun.latestClean(mac.fixture.directory, newerThan: nil))
        #expect(KeyFindRun.latestClean(mac.fixture.directory, newerThan: Date().addingTimeInterval(60)) == nil)
        let back = KeyFindRun.undo(
            clean, secrets: mac.fixture.environment(), home: mac.home.path, ink: Ink(colorOffPalette), ask: { _ in 0 })
        #expect(back.lines == ["  ✓ 3 back in 2 files"])
        #expect(try text(env) == mac.env)
        #expect(try text(zshrc) == mac.zshrc)
        #expect(KeyFindRun.latestClean(mac.fixture.directory, newerThan: nil) == nil, "undone once")
    }

    @Test func undoLeavesALineThatChangedSince() throws {
        let mac = try mac()
        _ = run(mac)
        _ = run(mac, clean: true)
        let env = mac.shop.appendingPathComponent(".env")
        try Data("STRIPE_SECRET_KEY=mine\nGITHUB_TOKEN=\n".utf8).write(to: env)
        let clean = try #require(KeyFindRun.latestClean(mac.fixture.directory, newerThan: nil))
        let back = KeyFindRun.undo(
            clean, secrets: mac.fixture.environment(), home: mac.home.path, ink: Ink(colorOffPalette), ask: { _ in 0 })
        #expect(back.lines.contains { $0.contains("1 left out") })
        #expect(try text(env) == "STRIPE_SECRET_KEY=mine\nGITHUB_TOKEN=\(FakeKeys.github)\n")
    }

    @Test func theWalkSkipsWhatIsNotTheirs() throws {
        let mac = try mac()
        for path in ["Library/app", "code/shop/node_modules/pkg", "Documents/secret"] {
            let folder = mac.home.appendingPathComponent(path, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("A_KEY=\(FakeKeys.github)\n".utf8).write(to: folder.appendingPathComponent(".env"))
        }
        #expect(KeyFind.projects(home: mac.home, here: mac.home, seen: []).roots.map(\.lastPathComponent) == ["shop"])
    }
}
