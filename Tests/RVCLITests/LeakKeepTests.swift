import Foundation
import RVIsolation
import RVTheme
import Synchronization
import Testing
@testable import RVCLI
@testable import RVSecrets
import RVDomain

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
        ("a.js", "run('curl -H \"\(key)\" https://x')"),
        ("bot.py", "run('curl -H \"\(key)\"')"),
        ("a.js", "const seen = { \"\(key)\": true };"),
        ("a.js", "  \"\(key)\": true,"),
    ])
    func leavesAnythingElseAlone(path: String, line: String) throws {
        let language = try #require(LeakLanguage(path: path))
        #expect(LeakRewrite.rewrite(
            line: line, token: Self.key, name: "ANTHROPIC_API_KEY", language: language,
            file: "import os\nimport Foundation\n") == nil)
    }

    /// Where code would not be code: a JSX attribute or text, and a line
    /// inside a string opened higher up.
    @Test(arguments: [
        ("App.tsx", "<Client apiKey=\"\(key)\" />", "<Client apiKey=\"\(key)\" />\n"),
        ("App.tsx", "  apiKey=\"\(key)\"", "<Client\n  apiKey=\"\(key)\"\n/>\n"),
        ("App.tsx", "<p>\"\(key)\"</p>", "<p>\"\(key)\"</p>\n"),
        ("a.js", "  key: \"\(key)\"", "const y = `\n  key: \"\(key)\"\n`;\n"),
        ("bot.py", "  key: \"\(key)\"", "import os\ny = \"\"\"\n  key: \"\(key)\"\n\"\"\"\n"),
        ("C.swift", "  key: \"\(key)\"", "import Foundation\nlet y = \"\"\"\n  key: \"\(key)\"\n\"\"\"\n"),
    ])
    func leavesTextThatIsNotCodeAlone(path: String, line: String, file: String) throws {
        let language = try #require(LeakLanguage(path: path))
        #expect(LeakRewrite.rewrite(
            line: line, token: Self.key, name: "ANTHROPIC_API_KEY", language: language, file: file) == nil)
    }

    /// Code in a file that also has JSX is still rewritten.
    @Test(arguments: [
        ("const key = \"\(key)\";", "const key = process.env.N;"),
        ("<Client apiKey={\"\(key)\"} />", "<Client apiKey={process.env.N} />"),
        ("client.key = '\(key)';", "client.key = process.env.N;"),
    ])
    func rewritesCodeBesideJSX(line: String, expected: String) {
        let file = "const a = `x`;\n\(line)\nexport const B = () => <br />;\n"
        #expect(LeakRewrite.rewrite(
            line: line, token: Self.key, name: "N", language: .javascript, file: file)?.line == expected)
    }

    /// `import os` inside a function does not reach the line.
    @Test func anIndentedPythonImportDoesNotCount() {
        #expect(LeakRewrite.importsModule("def f():\n    import os\n", python: true) == false)
        #expect(LeakRewrite.importsModule("import os  \r\nk = 1\n", python: true))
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

    func seams(
        _ world: World, gate: KeysGate = .open, answer: String? = "", check: KeyCheck = .works(200),
        owner: KeepOwnerCheck = .approves, commitsTheIndex: Bool = true
    ) -> LeakKeep.Seams {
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
            restage: { contents in
                world.staged.withLock { staged in
                    for (path, data) in contents { staged[path] = data }
                }
                return true
            },
            owner: owner,
            commitsTheIndex: { commitsTheIndex },
            scan: {
                let leaked = world.staged.withLock { $0.values.contains { String(decoding: $0, as: UTF8.self).contains(LeakKeepTests.key) } }
                return .success(leaked ? (LeakKeepTests.stop, true) : ("No secrets in staged files.\n", false))
            },
            findings: { [LeakKeepTests.finding] })
    }

    func stored(_ fixture: SecretsCLIFixture, _ name: String) -> Data? {
        fixture.keychain.items.withLock { $0["\(SecretKeychain.service)/\(name)"] }
    }

    @Test func oneKeystrokeKeepsRewritesAndCommits() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let world = World()
        let result = try await LeakKeep.hookRun(secrets: fixture.environment(), seams: seams(world)).get()
        #expect(world.asked.withLock { $0 } == ["◆ rv config.ts:3 holds a real Anthropic key. Keep it instead? ⏎ "])
        #expect(result.text == "✓ Kept, line rewritten, committed.\n")
        #expect(result.failed == false)
        #expect(stored(fixture, "ANTHROPIC_API_KEY") == Data(Self.key.utf8))
        let staged = String(decoding: world.staged.withLock { $0["config.ts"]! }, as: UTF8.self)
        #expect(staged == "import Anthropic from \"@anthropic-ai/sdk\";\n\nconst client = new Anthropic({ apiKey: process.env.ANTHROPIC_API_KEY });\n")
        #expect(world.files.withLock { $0["config.ts"] } == world.staged.withLock { $0["config.ts"] })
    }

    @Test func agentsAndPipesKeepTodaysStopExactly() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        for gate in [KeysGate.agent(.claude), .noTerminal, .automation] {
            let world = World()
            let result = try await LeakKeep.hookRun(secrets: fixture.environment(), seams: seams(world, gate: gate)).get()
            #expect(result.text == Self.stop)
            #expect(result.failed)
            #expect(world.asked.withLock { $0.isEmpty })
            #expect(world.files.withLock { $0["config.ts"] } == Data(Self.file.utf8))
        }
        #expect(stored(fixture, "ANTHROPIC_API_KEY") == nil)
    }

    @Test func aNoOrNoAnswerIsTodaysStop() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        for answer in ["n", nil] {
            let world = World()
            let result = try await LeakKeep.hookRun(secrets: fixture.environment(), seams: seams(world, answer: answer)).get()
            #expect(result.text == Self.stop)
            #expect(result.failed)
            #expect(world.files.withLock { $0["config.ts"] } == Data(Self.file.utf8))
        }
        #expect(stored(fixture, "ANTHROPIC_API_KEY") == nil)
    }

    @Test func aRejectedKeyIsNotKeptAndTheCommitStops() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let world = World()
        let result = try await LeakKeep.hookRun(secrets: fixture.environment(), seams: seams(world, check: .rejected(401))).get()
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
    @Test func aRealRepositoryIsRewrittenAndRestaged() async throws {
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
        seams.owner = KeepOwnerCheck.approves
        let result = try await LeakKeep.hookRun(secrets: fixture.environment(), seams: seams).get()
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
        let partial = try await LeakKeep.hookRun(secrets: fixture.environment(), seams: seams).get()
        #expect(partial.failed)
        #expect(partial.text.hasPrefix("✕ pay.ts:1  stripe-secret-key\n"))
        #expect(stored(fixture, "STRIPE_SECRET_KEY") == nil)
        #expect(world.asked.withLock { $0.count } == asked)
    }

    static func git(_ work: URL, _ args: [String], environment: [String: String]? = nil) throws -> String {
        let process = Process()
        let out = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", work.path] + args
        if let environment { process.environment = environment }
        process.standardOutput = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "git \(args)")
        return String(decoding: data, as: UTF8.self)
    }

    /// Review: an agent can unset its markers and fake a pty under
    /// `script`, so the terminal gate is not proof. The owner check decides.
    @Test func theOwnerCheckDecidesEvenAtATerminal() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let world = World()
        let asked = Mutex<[String]>([])
        let refusing = KeepOwnerCheck { summary in
            asked.withLock { $0.append(summary) }
            return .refused("rv: owner check refused")
        }
        let result = try await LeakKeep.hookRun(secrets: fixture.environment(), seams: seams(world, owner: refusing)).get()
        #expect(result.text == "✕ rv: owner check refused · nothing kept\n" + Self.stop)
        #expect(result.failed)
        #expect(asked.withLock { $0 } == ["keep ANTHROPIC_API_KEY in rv (an Anthropic key at config.ts:3)"])
        #expect(stored(fixture, "ANTHROPIC_API_KEY") == nil)
        #expect(world.files.withLock { $0["config.ts"] } == Data(Self.file.utf8))
        #expect(world.staged.withLock { $0["config.ts"] } == Data(Self.file.utf8))
    }

    /// Review: `git commit -- <paths>` hands the hook a temporary index;
    /// restaging it would leave the key in `.git/index`. No offer then.
    @Test func aPartialCommitGetsTodaysStop() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let world = World()
        let result = try await LeakKeep.hookRun(
            secrets: fixture.environment(), seams: seams(world, commitsTheIndex: false)).get()
        #expect(result.text == Self.stop)
        #expect(result.failed)
        #expect(world.asked.withLock { $0.isEmpty })
        #expect(stored(fixture, "ANTHROPIC_API_KEY") == nil)
    }

    @Test func onlyTheRepositorysOwnIndexIsTheCommitsIndex() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let work = fixture.directory.appendingPathComponent("repo-index")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        _ = try Self.git(work, ["init", "-q"])
        let gitDirectory = work.appendingPathComponent(".git").path
        #expect(SecretGitHook.commitsTheRealIndex(workTree: work, environment: [:]))
        // What git 2.43 passes for a plain `git commit`: relative to the hook's
        // directory, the top of the work tree.
        #expect(SecretGitHook.commitsTheRealIndex(
            workTree: work, environment: ["GIT_INDEX_FILE": ".git/index"], currentDirectory: work.path))
        #expect(SecretGitHook.commitsTheRealIndex(
            workTree: work, environment: ["GIT_INDEX_FILE": ".git/next-index-7.lock"], currentDirectory: work.path) == false)
        #expect(SecretGitHook.commitsTheRealIndex(workTree: work, environment: ["GIT_INDEX_FILE": gitDirectory + "/index"]))
        #expect(SecretGitHook.commitsTheRealIndex(workTree: work, environment: ["GIT_INDEX_FILE": gitDirectory + "/index.lock"]))
        #expect(SecretGitHook.commitsTheRealIndex(
            workTree: work, environment: ["GIT_INDEX_FILE": gitDirectory + "/next-index-4242.lock"]) == false)
        #expect(SecretGitHook.commitsTheRealIndex(
            workTree: work, environment: ["GIT_INDEX_FILE": fixture.directory.appendingPathComponent("index").path]) == false)
    }

    /// Review: staging went through `git add -- <path>`, a pathspec, so a
    /// staged `*.env` also added an untracked `prod.env`. Exact bytes at a
    /// literal path now.
    @Test func restagingNeverGlobsInOtherFiles() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let work = fixture.directory.appendingPathComponent("repo-glob")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        _ = try Self.git(work, ["init", "-q"])
        try Data("ANTHROPIC_API_KEY=\(Self.key)\n".utf8).write(to: work.appendingPathComponent("*.env"))
        _ = try Self.git(work, ["add", "--", ":(literal)*.env"])
        try Data("UNTRACKED=1\n".utf8).write(to: work.appendingPathComponent("prod.env"))

        var live = LeakKeep.Seams.live(workTree: work, secrets: fixture.environment(), palette: colorOffPalette)
        live.gate = { KeysGate.open }
        live.ask = { (_: String) -> String? in "" }
        live.checker = KeyChecker.fixed(.works(200))
        live.owner = KeepOwnerCheck.approves
        let result = try await LeakKeep.hookRun(secrets: fixture.environment(), seams: live).get()
        #expect(result.text == "✓ Kept, line rewritten, committed.\n")
        #expect(try Self.git(work, ["ls-files", "-z"]) == "*.env\0")
        #expect(try Self.git(work, ["show", ":*.env"]) == "ANTHROPIC_API_KEY=\n")
    }

    /// Review: the question waits on a person and a provider. A file that
    /// changed meanwhile, staged or on disk, is never overwritten.
    @Test func aFileChangedWhileRvAskedIsLeftAlone() async throws {
        let edited = Data((Self.file + "// edited meanwhile\n").utf8)
        for where_ in ["staged", "disk"] {
            let fixture = try SecretsCLIFixture()
            defer { fixture.tearDown() }
            let world = World()
            var changing = seams(world)
            changing.ask = { _ in
                if where_ == "staged" { world.staged.withLock { $0["config.ts"] = edited } }
                else { world.files.withLock { $0["config.ts"] = edited } }
                return ""
            }
            let result = try await LeakKeep.hookRun(secrets: fixture.environment(), seams: changing).get()
            #expect(result.text == "✕ config.ts changed while rv asked · nothing rewritten; the key is kept\n" + Self.stop)
            #expect(result.failed)
            let kept = where_ == "staged" ? world.files.withLock { $0["config.ts"] } : world.staged.withLock { $0["config.ts"] }
            #expect(kept == Data(Self.file.utf8))
        }
    }

    /// Review: `O_NOFOLLOW` guards the file, not the directories above it.
    @Test func aSymlinkedDirectoryOnTheWayIsRefused() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let root = fixture.directory.appendingPathComponent("repo-link")
        let outside = fixture.directory.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("real"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("x\n".utf8).write(to: root.appendingPathComponent("real/config.ts"))
        try Data("x\n".utf8).write(to: outside.appendingPathComponent("config.ts"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("sub"), withDestinationURL: outside)
        #expect(LeakKeep.contained("real/config.ts", in: root) != nil)
        #expect(LeakKeep.contained("config.ts", in: root) != nil)
        #expect(LeakKeep.contained("sub/config.ts", in: root) == nil)
        #expect(LeakKeep.contained("real/../sub/config.ts", in: root) == nil)
        #expect(LeakKeep.contained("/etc/passwd", in: root) == nil)
        #expect(LeakKeep.readRegularFile("real/config.ts", in: root, limit: 100) == Data("x\n".utf8))
        #expect(LeakKeep.readRegularFile("sub/config.ts", in: root, limit: 100) == nil)
        #expect(LeakKeep.overwrite("sub/config.ts", in: root, with: Data("y\n".utf8)) == false)
        #expect(try String(contentsOf: outside.appendingPathComponent("config.ts"), encoding: .utf8) == "x\n")
        // A hard link could point anywhere: refused too.
        try FileManager.default.linkItem(
            at: outside.appendingPathComponent("config.ts"), to: root.appendingPathComponent("hard.ts"))
        #expect(LeakKeep.readRegularFile("hard.ts", in: root, limit: 100) == nil)
        #expect(LeakKeep.overwrite("hard.ts", in: root, with: Data("y\n".utf8)) == false)
    }
}
