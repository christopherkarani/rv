import Foundation
import RVIsolation
import RVTheme
import Synchronization
import Testing
@testable import RVCLI

@Suite("Leak rewrite")
struct LeakRewriteTests {
    static let key = FakeKeys.anthropic

    @Test(arguments: [
        (".env", "ANTHROPIC_API_KEY=\(key)", "ANTHROPIC_API_KEY=", "ANTHROPIC_API_KEY"),
        ("app/.env.local", "export CLAUDE_KEY=\"\(key)\" # mine", "export CLAUDE_KEY= # mine", "CLAUDE_KEY"),
        ("prod.env", "  KEY='\(key)'", "  KEY=", "KEY"),
        ("config.json", "  \"apiKey\": \"\(key)\",", "  \"apiKey\": \"${ANTHROPIC_API_KEY}\",", "ANTHROPIC_API_KEY"),
        ("ci.yml", "  api_key: \(key)", "  api_key: \"${ANTHROPIC_API_KEY}\"", "ANTHROPIC_API_KEY"),
        ("ci.yaml", "  - '\(key)' # x", "  - \"${ANTHROPIC_API_KEY}\" # x", "ANTHROPIC_API_KEY"),
        ("config.ts", "const client = new Anthropic({ apiKey: \"\(key)\" });",
         "const client = new Anthropic({ apiKey: process.env.ANTHROPIC_API_KEY });", "ANTHROPIC_API_KEY"),
        ("a.mjs", "export const k = `\(key)`;", "export const k = process.env.ANTHROPIC_API_KEY;", "ANTHROPIC_API_KEY"),
        ("bot.py", "client = Anthropic(api_key='\(key)')", "client = Anthropic(api_key=os.environ[\"ANTHROPIC_API_KEY\"])", "ANTHROPIC_API_KEY"),
        ("Client.swift", "let key = \"\(key)\"", "let key = (ProcessInfo.processInfo.environment[\"ANTHROPIC_API_KEY\"] ?? \"\")", "ANTHROPIC_API_KEY"),
    ])
    func rewritesEachLanguage(path: String, line: String, expected: String, name: String) throws {
        let language = try #require(LeakLanguage(path: path))
        let file = "import os\nimport Foundation\n\(line)\n"
        let rewritten = try #require(LeakRewrite.rewrite(
            line: line, token: Self.key, name: "ANTHROPIC_API_KEY", language: language, file: file))
        #expect(rewritten == LeakRewrite.Rewritten(line: expected, name: name))
        #expect(rewritten.line.contains(Self.key) == false)
    }

    @Test(arguments: [
        ("config.ts", "const h = \"Bearer \(key)\";"),
        ("config.ts", "const k = \"\(key)\" + \"\(key)\";"),
        ("bot.py", "k = f\"\(key)\""),
        ("bot.py", "k = \"\"\"\(key)\"\"\""),
        ("Client.swift", "let k = \"\\(\"\(key)\")\""),
        (".env", "KEY=\(key)suffix"),
        (".env", "KEY=\(key) trailing"),
        ("ci.yml", "api_key: prefix-\(key)"),
    ])
    func leavesAnythingElseAlone(path: String, line: String) throws {
        let language = try #require(LeakLanguage(path: path))
        #expect(LeakRewrite.rewrite(
            line: line, token: Self.key, name: "ANTHROPIC_API_KEY", language: language,
            file: "import os\nimport Foundation\n") == nil)
    }

    @Test func pythonAndSwiftNeedTheirImport() {
        let py = "k = '\(Self.key)'"
        #expect(LeakRewrite.rewrite(line: py, token: Self.key, name: "N", language: .python, file: py) == nil)
        let swift = "let k = \"\(Self.key)\""
        #expect(LeakRewrite.rewrite(line: swift, token: Self.key, name: "N", language: .swift, file: swift) == nil)
    }

    @Test func otherFilesGetNoLanguage() {
        #expect(LeakLanguage(path: "leak.txt") == nil)
        #expect(LeakLanguage(path: "main.go") == nil)
        #expect(LeakLanguage(path: "Makefile") == nil)
    }
}

@Suite("Leak becomes a keep")
struct LeakKeepTests {
    static let key = FakeKeys.anthropic
    static let file = "import Anthropic from \"@anthropic-ai/sdk\";\n\nconst client = new Anthropic({ apiKey: \"\(key)\" });\n"
    static let finding = SecretLeakFinding(path: "config.ts", line: 3, secret: "anthropic-api-key")
    static let stop = "✕ config.ts:3  anthropic-api-key\n→ move it: rv secrets add ANTHROPIC_API_KEY\n"

    final class World: Sendable {
        let files = Mutex<[String: Data]>(["config.ts": Data(LeakKeepTests.file.utf8)])
        let staged = Mutex<[String: Data]>(["config.ts": Data(LeakKeepTests.file.utf8)])
        let asked = Mutex<[String]>([])
    }

    func seams(_ world: World, gate: KeysGate = .open, answer: String? = "", check: KeyCheck = .works(200)) -> LeakKeep.Seams {
        LeakKeep.Seams(
            gate: { gate },
            ask: { question in
                world.asked.withLock { $0.append(question) }
                return answer
            },
            checker: .fixed(check),
            staged: { path in world.staged.withLock { $0[path].map { Array($0) } } },
            worktree: { path in world.files.withLock { $0[path].map { Array($0) } } },
            write: { path, data in
                world.files.withLock { $0[path] = data }
                return true
            },
            restage: { paths in
                world.staged.withLock { staged in
                    for path in paths { staged[path] = world.files.withLock { $0[path] } }
                }
                return true
            },
            scan: {
                let leaked = world.staged.withLock { $0.values.contains { String(decoding: $0, as: UTF8.self).contains(LeakKeepTests.key) } }
                return .success(leaked ? (LeakKeepTests.stop, true) : ("No secrets in staged files.\n", false))
            },
            findings: { [LeakKeepTests.finding] })
    }

    func stored(_ fixture: SecretsCLIFixture, _ name: String) -> Data? {
        fixture.keychain.items.withLock { $0["\(SecretKeychain.service)/\(name)"] }
    }

    @Test func oneKeystrokeKeepsRewritesAndCommits() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let world = World()
        let result = try LeakKeep.hookRun(secrets: fixture.environment(), seams: seams(world)).get()
        #expect(world.asked.withLock { $0 } == ["◆ rv config.ts:3 holds a real Anthropic key. Keep it instead? ⏎ "])
        #expect(result.text == "✓ Kept, line rewritten, committed.\n")
        #expect(result.failed == false)
        #expect(stored(fixture, "ANTHROPIC_API_KEY") == Data(Self.key.utf8))
        let staged = String(decoding: world.staged.withLock { $0["config.ts"]! }, as: UTF8.self)
        #expect(staged == "import Anthropic from \"@anthropic-ai/sdk\";\n\nconst client = new Anthropic({ apiKey: process.env.ANTHROPIC_API_KEY });\n")
        #expect(world.files.withLock { $0["config.ts"] } == world.staged.withLock { $0["config.ts"] })
    }

    @Test func agentsAndPipesKeepTodaysStopExactly() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        for gate in [KeysGate.agent(.claude), .noTerminal, .automation] {
            let world = World()
            let result = try LeakKeep.hookRun(secrets: fixture.environment(), seams: seams(world, gate: gate)).get()
            #expect(result.text == Self.stop)
            #expect(result.failed)
            #expect(world.asked.withLock { $0.isEmpty })
            #expect(world.files.withLock { $0["config.ts"] } == Data(Self.file.utf8))
        }
        #expect(stored(fixture, "ANTHROPIC_API_KEY") == nil)
    }

    @Test func aNoOrNoAnswerIsTodaysStop() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        for answer in ["n", nil] {
            let world = World()
            let result = try LeakKeep.hookRun(secrets: fixture.environment(), seams: seams(world, answer: answer)).get()
            #expect(result.text == Self.stop)
            #expect(result.failed)
            #expect(world.files.withLock { $0["config.ts"] } == Data(Self.file.utf8))
        }
        #expect(stored(fixture, "ANTHROPIC_API_KEY") == nil)
    }

    @Test func aRejectedKeyIsNotKeptAndTheCommitStops() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let world = World()
        let result = try LeakKeep.hookRun(secrets: fixture.environment(), seams: seams(world, check: .rejected(401))).get()
        #expect(result.text == "✕ Anthropic turned it down (401) · nothing kept\n" + Self.stop)
        #expect(result.failed)
        #expect(stored(fixture, "ANTHROPIC_API_KEY") == nil)
        #expect(world.files.withLock { $0["config.ts"] } == Data(Self.file.utf8))
    }

    @Test func noOfferUnlessEveryFindingCanBeKept() {
        let bytes = Array(Self.file.utf8)
        let both = { (_: String) -> [UInt8]? in bytes }
        // A plain-text file.
        #expect(LeakPlan.make(
            findings: [SecretLeakFinding(path: "leak.txt", line: 3, secret: "anthropic-api-key")], defined: [],
            staged: both, worktree: both) == nil)
        // A value rv already keeps.
        #expect(LeakPlan.make(
            findings: [SecretLeakFinding(path: "config.ts", line: 3, secret: "ANTHROPIC_API_KEY")],
            defined: ["ANTHROPIC_API_KEY"], staged: both, worktree: both) == nil)
        // The file on disk differs from what is staged.
        #expect(LeakPlan.make(
            findings: [Self.finding], defined: [], staged: both, worktree: { _ in bytes + [10] }) == nil)
        // A private key, a JWT: no provider to keep it for.
        #expect(LeakPlan.make(
            findings: [Self.finding, SecretLeakFinding(path: "config.ts", line: 1, secret: "jwt")], defined: [],
            staged: both, worktree: both) == nil)
        // A `.env` name that sends to another provider.
        let wrong = Array("OPENAI_API_KEY=\(Self.key)\n".utf8)
        #expect(LeakPlan.make(
            findings: [SecretLeakFinding(path: ".env", line: 1, secret: "anthropic-api-key")], defined: [],
            staged: { _ in wrong }, worktree: { _ in wrong }) == nil)
        // The plain case.
        let plan = LeakPlan.make(findings: [Self.finding], defined: [], staged: both, worktree: both)
        #expect(plan?.offers.map(\.name) == ["ANTHROPIC_API_KEY"])
    }

    /// The whole path against a real repository: the scan, the rewrite on
    /// disk, `git add`, and the second scan.
    @Test func aRealRepositoryIsRewrittenAndRestaged() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let work = fixture.directory.appendingPathComponent("repo-leak-keep")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        func git(_ args: [String]) throws -> String {
            let process = Process()
            let out = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", work.path] + args
            process.standardOutput = out
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
            return String(decoding: data, as: UTF8.self)
        }
        _ = try git(["init", "-q"])
        try Data(Self.file.utf8).write(to: work.appendingPathComponent("config.ts"))
        _ = try git(["add", "config.ts"])

        let world = World()
        var seams = LeakKeep.Seams.live(workTree: work, secrets: fixture.environment(), palette: colorOffPalette)
        seams.gate = { KeysGate.open }
        seams.ask = { (question: String) -> String? in
            world.asked.withLock { $0.append(question) }
            return ""
        }
        seams.checker = KeyChecker.fixed(.works(200))
        let result = try LeakKeep.hookRun(secrets: fixture.environment(), seams: seams).get()
        #expect(result.text == "✓ Kept, line rewritten, committed.\n")
        #expect(result.failed == false)
        #expect(world.asked.withLock { $0 } == ["◆ rv config.ts:3 holds a real Anthropic key. Keep it instead? ⏎ "])
        let rewritten = "import Anthropic from \"@anthropic-ai/sdk\";\n\nconst client = new Anthropic({ apiKey: process.env.ANTHROPIC_API_KEY });\n"
        #expect(try String(contentsOf: work.appendingPathComponent("config.ts"), encoding: .utf8) == rewritten)
        #expect(try git(["show", ":config.ts"]) == rewritten)
        #expect(stored(fixture, "ANTHROPIC_API_KEY") == Data(Self.key.utf8))

        // Partly staged: the file on disk is not what is staged, so no offer.
        let live = "sk_" + "live_" + "4eC39HqLyjWDarjtT1zdp7dcXz"
        let pay = "const stripe = new Stripe(\"\(live)\");\n"
        try Data(pay.utf8).write(to: work.appendingPathComponent("pay.ts"))
        _ = try git(["add", "pay.ts"])
        try Data((pay + "// unstaged\n").utf8).write(to: work.appendingPathComponent("pay.ts"))
        let asked = world.asked.withLock { $0.count }
        let partial = try LeakKeep.hookRun(secrets: fixture.environment(), seams: seams).get()
        #expect(partial.failed)
        #expect(partial.text.hasPrefix("✕ pay.ts:1  stripe-secret-key\n"))
        #expect(stored(fixture, "STRIPE_SECRET_KEY") == nil)
        #expect(world.asked.withLock { $0.count } == asked)
    }
}
