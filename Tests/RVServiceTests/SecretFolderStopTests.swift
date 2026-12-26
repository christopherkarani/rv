#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVHistory
import RVHooks
import RVPolicy
import Testing
@testable import RVEngine
@testable import RVService

/// A command that prints a secret file without naming it stops where that
/// file is, and runs where it is not (`SecretFolderStop`).
@Suite("Secret folder stop", .timeLimit(.minutes(4)))
struct SecretFolderStopTests {
    private static let key = "STRIPE_KEY=sk_fake_4eC39HqLyjWDarjtT1zdp7dc"
    /// So little time that a look is over before it begins.
    private static let none: Duration = .seconds(-10)

    /// A repository with `files` in it, all of them untracked, and a home.
    private final class Project {
        let folder: URL
        let home: HomeDirectory

        init(_ files: [String: String]) throws {
            folder = try GitFixture.repository()
            let homeFolder = FileManager.default.temporaryDirectory.appendingPathComponent("rv-secret-home-\(UUID().uuidString)")
            home = try #require(HomeDirectory(validating: homeFolder.path))
            try FileManager.default.createDirectory(at: RVPolicyPaths.configDirectory(home: home), withIntermediateDirectories: true)
            for (path, text) in files { try write(text, to: path) }
        }

        deinit {
            RVServiceTests.remove(home)
            try? FileManager.default.removeItem(at: folder)
        }

        func write(_ text: String, to path: String) throws {
            let file = path.hasPrefix("~/") ? URL(fileURLWithPath: home.rawValue + path.dropFirst()) : folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
        }

        func result(_ command: String, in below: String = "") async throws -> EvaluationResult {
            let cwd = try #require(WorkingDirectory(validating: below.isEmpty ? folder.path : folder.path + "/" + below))
            return await LeanStopsTests.verdict(command, home: home, cwd: cwd).result
        }

        /// The file a stop names, or nil when the command runs.
        func secretPrinted(by command: String, in below: String = "") async throws -> String? {
            let result = try await result(command, in: below)
            guard case .deny(let deny) = result.decision else {
                #expect(result.decision == .allow, "\(command)")
                return nil
            }
            #expect(deny.ruleID.pack == .coreSecrets, "\(command)")
            return UnnamedSecretRead(reason: deny.reason)?.file
        }
    }

    private static func shop() throws -> Project {
        try Project([
            ".gitignore": ".env\nnode_modules/\n", ".env": "PORT=3000\n\(key)\n", "app.py": "KEY = 1  # TODO\n",
            "packages/api/.env.local": "\(key)\n", "packages/api/server.js": "listen(3000)\n",
            "node_modules/pkg/.env": "\(key)\n", ".env.example": "STRIPE_KEY=your-key-here\n", "build/x.txt": "x",
        ])
    }

    @Test(arguments: [
        "grep -rn STRIPE .", "grep -r '' .", "rg --hidden --no-ignore STRIPE", "find . -maxdepth 1 -type f | xargs cat",
        "find . -maxdepth 1 -type f -exec cat {} +", "for f in $(ls -A); do cat \"$f\"; done", "ls -A | xargs cat",
        "git ls-files -o --ignored --exclude-standard | xargs cat",
        "python3 -c \"import os\nfor f in os.listdir('.'): print(open(f).read())\"",
        "rg -uu --passthru zzz", "rg --pre cat -uu STRIPE", "rg -uu --files-without-match zzz | xargs cat", "RIPGREP_CONFIG_PATH=rc rg STRIPE",
        "find . -maxdepth 1 -type f -exec dd if={} \\;",
        // The name comes out of another command.
        "echo .env | xargs cat", "cat $(echo .env)", "printf '%s\\n' .env app.py | xargs head -5",
        // The lean list lets the other half of these run.
        "grep -rn STRIPE . > /tmp/rv-secret-out.txt; cat /tmp/rv-secret-out.txt", "rm -rf build && grep -rn STRIPE .",
        "echo \"$(grep -rn STRIPE .)\"", "bash -c 'grep -rn STRIPE .'",
    ])
    func aCommandThatPrintsItStops(_ command: String) async throws {
        let shop = try Self.shop()
        #expect(try await shop.secretPrinted(by: command) == ".env", "\(command)")
    }

    @Test(arguments: [
        "grep -rn TODO .", "grep -rn PORT .", "grep -rl STRIPE .", "rg STRIPE", "git grep STRIPE", "git ls-files | xargs cat",
        "grep -rn STRIPE . --exclude='.env*'", "grep -rn STRIPE --exclude=.env --exclude=.env.local .",
        "find . -type f ! -name '.env*' ! -path './.git/*' -exec cat {} +", "find . -name '*.py' | xargs cat", "ls -A", "cat *.py",
        "find . -type f | wc -l", "ls | xargs cat", "rm -rf build && grep -rn TODO .", "rg --passthru TODO app.py",
        "echo app.py | xargs cat", "cat $(echo app.py)", "echo .env.example | xargs cat", "test -s app.py && cat $_",
        "echo .env | xargs ls -l", "cat a*",
    ])
    func aCommandThatDoesNotRuns(_ command: String) async throws {
        let shop = try Self.shop()
        #expect(try await shop.secretPrinted(by: command) == nil, "\(command)")
    }

    /// `$_` carries the name on, so the file `test` names counts as read.
    @Test func aNameCarriedToTheNextCommandStops() async throws {
        let result = try await Self.shop().result("test -s .env && cat $_")
        guard case .deny(let deny) = result.decision else {
            Issue.record("ran")
            return
        }
        #expect(deny.ruleID.pack == .coreSecrets)
    }

    @Test func theStopNamesTheFileFromWhereTheAgentIs() async throws {
        let shop = try Self.shop()
        #expect(try await shop.secretPrinted(by: "grep -rn STRIPE packages") == "packages/api/.env.local")
        #expect(try await shop.secretPrinted(by: "grep -rn STRIPE .", in: "packages/api") == ".env.local")
        try shop.write("//registry.npmjs.org/:_authToken=npm_abcdefghijklmnop\n", to: "~/.npmrc")
        let result = try await shop.result("find ~ -maxdepth 1 -type f | xargs cat")
        guard case .deny(let deny, let matched) = result.outcome else {
            Issue.record("ran")
            return
        }
        #expect(deny.ruleID == RuleID(pack: .coreSecrets, pattern: "npmrc"))
        #expect(deny.reason == UnnamedSecretRead(file: "~/.npmrc").reason)
        #expect(matched?.matchedText == "~/.npmrc")
        #expect(HookAuthorization.isPinned(result))
    }

    /// The same search runs where there is nothing to print.
    @Test func whereNoSecretIsNothingStops() async throws {
        let plain = try Project([
            "app.py": "KEY = 1\n", ".env.example": "STRIPE_KEY=your-key-here\n", ".env": "PORT=3000\nNODE_ENV=development\n",
            "node_modules/pkg/.env": "\(Self.key)\n", "cache/CACHEDIR.TAG": "", "cache/.env": "\(Self.key)\n",
        ])
        for command in ["grep -rn KEY .", "grep -r '' .", "find . -type f | xargs cat", "cat .*", "rg -uu ."] {
            #expect(try await plain.secretPrinted(by: command) == nil, "\(command)")
        }
    }

    @Test func aTrackedSecretIsOnGitsList() async throws {
        let shop = try Self.shop()
        try GitFixture.git(["add", "-f", ".env"], in: shop.folder)
        for command in ["git ls-files | xargs cat", "git grep STRIPE"] {
            #expect(try await shop.secretPrinted(by: command) == ".env", "\(command)")
        }
        // Version 4 of the index writes a name as what the one before leaves out.
        try GitFixture.git(["update-index", "--index-version", "4"], in: shop.folder)
        #expect(try await shop.secretPrinted(by: "git grep STRIPE") == ".env")
    }

    @Test func aLinkLeadsToIt() async throws {
        let shop = try Project(["app/main.py": "x\n", "shared/settings": "\(Self.key)\n"])
        try FileManager.default.createSymbolicLink(
            atPath: shop.folder.path + "/app/.env", withDestinationPath: "../shared/settings")
        #expect(try await shop.secretPrinted(by: "ls -A | xargs cat", in: "app") == ".env")
        #expect(try await shop.secretPrinted(by: "grep -Rn STRIPE .", in: "app") == ".env")
        // These two pass over links.
        #expect(try await shop.secretPrinted(by: "grep -rn STRIPE .", in: "app") == nil)
        #expect(try await shop.secretPrinted(by: "find . -type f | xargs cat", in: "app") == nil)
    }

    @Test func aLinkByAnyNameLeadsToIt() async throws {
        let shop = try Self.shop()
        try FileManager.default.createSymbolicLink(atPath: shop.folder.path + "/settings", withDestinationPath: ".env")
        #expect(try await shop.secretPrinted(by: "cat s*") == "settings")
        #expect(try await shop.secretPrinted(by: "cat a*") == nil)
    }

    /// 1Password's `.env` is a pipe that asks before it hands out: rv says
    /// no without opening it.
    @Test func aPipeIsNotOpened() async throws {
        let shop = try Project(["app.py": "x\n"])
        // unsafe: mkfifo gets a String argument as a C string that lives for the call.
        #expect(unsafe mkfifo(shop.folder.path + "/.env", 0o600) == 0)
        #expect(try await shop.secretPrinted(by: "ls -A | xargs cat") == ".env")
        #expect(try await shop.secretPrinted(by: "grep -rn PORT .") == nil)
    }

    /// A link to such a pipe is no more read than the pipe: reading waits
    /// for a writer that may never come.
    @Test func aLinkToAPipeIsNotOpened() async throws {
        let shop = try Project(["app.py": "x\n"])
        let pipe = shop.home.rawValue + "/pipe"
        // unsafe: mkfifo gets a String argument as a C string that lives for the call.
        #expect(unsafe mkfifo(pipe, 0o600) == 0)
        try FileManager.default.createSymbolicLink(atPath: shop.folder.path + "/.env", withDestinationPath: pipe)
        #expect(try await shop.secretPrinted(by: "grep -Rn PORT .") == nil)
        #expect(try await shop.secretPrinted(by: "ls -A | xargs cat") == ".env")
    }

    /// Git reads `info/exclude` from the main repository for a linked
    /// worktree, whose `.git` is a file.
    @Test func aLinkedWorktreeIgnoresWhatTheMainOneDoes() async throws {
        let main = try GitFixture.repository()
        defer { try? FileManager.default.removeItem(at: main) }
        try ".env\n".write(to: main.appendingPathComponent(".git/info/exclude"), atomically: true, encoding: .utf8)
        let tree = main.deletingLastPathComponent().appendingPathComponent("rv-secret-tree-\(UUID().uuidString)")
        try GitFixture.git(["worktree", "add", "-q", tree.path, "feature"], in: main)
        defer { try? FileManager.default.removeItem(at: tree) }
        for file in [".env", "notes.txt"] {
            try "\(Self.key)\n".write(to: tree.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        let ignored = try GitFixture.git(["ls-files", "-oi", "--exclude-standard"], in: tree)
        #expect(ignored == ".env")
        let records = try #require(GitRecords(of: tree.path, home: nil))
        #expect(records.allows(tree.path + "/.env", .onlyIgnored))
        #expect(records.allows(tree.path + "/notes.txt", .onlyIgnored) == false)
    }

    /// Files the owner said agents may read are no secret.
    @Test func anAllowedPathRuns() throws {
        let shop = try Self.shop()
        let cwd = try #require(WorkingDirectory(validating: shop.folder.path))
        let command = ShellCommand(rawValue: "ls -A | xargs cat")
        for (allowed, wanted) in [(SecretAllowPathSet.empty, ".env"), (SecretAllowPathSet(literals: [shop.folder.path + "/.env"]), nil)] {
            let secrets = SecretPathDecider(allowPaths: allowed, home: HomePath(validating: shop.home.rawValue))
            let result = SecretFolderStop.tighten(EvaluationResult(outcome: .plain), command: command, secretPaths: secrets, cwd: cwd)
            guard case .deny(let deny) = result.decision else {
                #expect(wanted == nil)
                continue
            }
            #expect(UnnamedSecretRead(reason: deny.reason)?.file == wanted)
        }
    }

    // MARK: Claude Code's own grep, and search tools

    /// What Claude Code 2.1.357 keeps of its shell, shortened.
    private static let snapshot = """
        nvm () {
            echo x
        }
        unalias grep 2>/dev/null || true
        function grep {
          if [[ -x /opt/claude ]]; then
            ARGV0=ugrep /opt/claude -G --ignore-files --hidden -I --exclude-dir=.git ${1+"$@"}
          fi
        }
        export PATH=/bin
        """

    private static func ran(_ command: String, _ project: Project, host: LedgerHost, in below: String = "") async throws -> Bool {
        let cwd = try #require(WorkingDirectory(validating: project.folder.path + below))
        let result = await GatedEvaluate().peekVerdict(
            command: ShellCommand(rawValue: command), cwd: cwd, home: project.home, grants: EphemeralAllowOnceTable(),
            now: Date(timeIntervalSince1970: 1_800_000_000), allowlist: { .empty }, host: host).result
        return result.decision == .allow
    }

    /// Its `grep` passes over what the folder's `.gitignore` files name, so
    /// `grep -r` prints no `.env` there. Any other `grep` does.
    @Test func claudesOwnGrepPassesOverIgnoredFiles() async throws {
        let shop = try Self.shop()
        try shop.write("x", to: "packages/api/.env")
        try shop.write("\(Self.key)\n", to: "packages/api/.env")
        try FileManager.default.removeItem(atPath: shop.folder.path + "/packages/api/.env.local")
        #expect(try await Self.ran("grep -rn STRIPE .", shop, host: .hook(.claude)) == false)
        try shop.write(Self.snapshot, to: "~/.claude/shell-snapshots/snapshot-zsh-a.sh")
        for command in ["grep -rn STRIPE .", "cd packages && cd .. && grep -rn STRIPE . | head", "x=$(grep -rn STRIPE .); echo $x"] {
            #expect(try await Self.ran(command, shop, host: .hook(.claude)), "\(command)")
        }
        for command in [
            "command grep -rn STRIPE .", "/usr/bin/grep -rn STRIPE .", "bash -c 'grep -rn STRIPE .'", "grep -rlZ STRIPE . | xargs -0 cat",
            "find . -type f | xargs grep STRIPE", "find . -type f | xargs cat", "unset -f grep; grep -rn STRIPE .",
            "grep -rn --no-ignore-files STRIPE .", "egrep -rn STRIPE .",
            // The rule is in a folder above the one it looks in.
            "grep -rn STRIPE packages",
        ] {
            #expect(try await Self.ran(command, shop, host: .hook(.claude)) == false, "\(command)")
        }
        #expect(try await Self.ran("grep -rn STRIPE .", shop, host: .hook(.claude), in: "/packages/api") == false)
        #expect(try await Self.ran("grep -rn STRIPE .", shop, host: .hook(.codex)) == false)
        // One more session, whose `grep` is the system's: rv can't tell which asks.
        try shop.write("export PATH=/bin\n", to: "~/.claude/shell-snapshots/snapshot-bash-b.sh")
        #expect(try await Self.ran("grep -rn STRIPE .", shop, host: .hook(.claude)) == false)
    }

    @Test func theLastDefinitionOfGrepCounts() {
        #expect(ClaudeShell.definesOwnGrep(Self.snapshot))
        #expect(ClaudeShell.definesOwnGrep("function grep {\n  ugrep --ignore-files x\n}\n"))
        #expect(ClaudeShell.definesOwnGrep(Self.snapshot + "\nfunction grep {\n  command grep x\n}\n") == false)
        #expect(ClaudeShell.definesOwnGrep("gg () {\n  ugrep --ignore-files x\n}\n") == false)
        #expect(ClaudeShell.definesOwnGrep("") == false)
    }

    /// `Grep` and its like: the file door looks at what they print.
    @Test(arguments: [GuardMode.enforce, .observe])
    func aSearchToolThatPrintsItStops(_ mode: GuardMode) throws {
        let shop = try Self.shop()
        let cwd = try #require(WorkingDirectory(validating: shop.folder.path))
        func stopped(_ search: String?, path: String = ".") -> String? {
            var action = FileToolAction.decoded(toolName: "Read", paths: path)
            action?.search = search.map(ShellCommand.init(rawValue:))
            guard let action else { return "no action" }
            let result = GatedEvaluate().runFile(
                action, home: shop.home, cwd: cwd, host: .hook(.claude), now: Date(), guardMode: mode)
            guard case .deny(let deny) = result.decision else { return nil }
            return UnnamedSecretRead(reason: deny.reason)?.file ?? deny.ruleID.rawValue
        }
        // `.env` is ignored here; the package's own file is not.
        #expect(stopped("rg -n --hidden -e 'STRIPE' -- '.'") == "packages/api/.env.local")
        #expect(stopped("rg -n --hidden -e 'STRIPE' -- 'packages'", path: "packages") == "packages/api/.env.local")
        #expect(stopped("rg -n -e 'STRIPE' -- '.'") == nil)
        #expect(stopped("rg -n --hidden -e 'listen' -- '.'") == nil)
        #expect(stopped("rg -n --hidden -g '!.env*' -e 'STRIPE' -- '.'") == nil)
        #expect(stopped(nil) == nil)
        #expect(stopped("rg -n --hidden -e 'x' -- '.env'", path: ".env") == "core.secrets:env")
    }

    /// The owner allowed `.env` alone; `.env*` selects its neighbours too.
    @Test func aSearchByGlobIsJudgedByEveryFileItPrints() throws {
        let shop = try Project([".env": "\(Self.key)\n", ".env.example": "KEY=your-key-here\n", "app.py": "KEY = 1\n"])
        let cwd = try #require(WorkingDirectory(validating: shop.folder.path))
        func stopped(_ glob: String) throws -> String? {
            let call = #"{"hook_event_name":"PreToolUse","tool_name":"Grep","tool_input":{"pattern":".","output_mode":"content","glob":"\#(glob)"}}"#
            guard case .request(.file(_, let file, _, _)) = ClaudeHostCodec().decode(call) else {
                Issue.record("not a file call")
                return nil
            }
            let result = GatedEvaluate.fileRuling(
                file, allowPaths: SecretAllowPathSet(literals: [".env", shop.folder.path + "/.env"]), hostConfig: nil,
                home: shop.home, cwd: cwd)
            guard case .deny(let deny) = result.decision else { return nil }
            return UnnamedSecretRead(reason: deny.reason)?.file ?? deny.ruleID.rawValue
        }
        for glob in [".env", ".env*", "*.py"] { #expect(try stopped(glob) == nil, "\(glob)") }
        try shop.write("\(Self.key)\n", to: ".env.production")
        #expect(try stopped(".env*") == ".env.production")
        #expect(try stopped("*.{py,production}") == ".env.production")
        #expect(try stopped(".env") == nil)
    }

    // MARK: What it can't finish

    @Test func aLookThatRunsOutOfTimeSaysSo() throws {
        let shop = try Self.shop()
        let secrets = SecretPathDecider(home: HomePath(validating: shop.home.rawValue))
        let prints = try #require(FolderReads.prints(
            by: ShellCommand(rawValue: "grep -rn TODO ."), in: .init(folder: shop.folder.path, home: shop.home.rawValue, project: nil)))
        var look = SecretFolderLook(
            secretPaths: secrets, cpu: .seconds(1), deadline: .now.advanced(by: .seconds(-1)))
        #expect(look.find(in: prints) == .unfinished(folder: shop.folder.path))
        var whole = SecretFolderLook(secretPaths: secrets)
        #expect(whole.find(in: prints) == .nothing)
    }

    /// A disk that is gone, or a macOS privacy question, holds one call to
    /// it for minutes (24 Dec 2026, Chris's Mac: 299 s).
    @Test func aDiskThatDoesNotAnswerHoldsNobodyUp() throws {
        let shop = try Self.shop()
        let secrets = SecretPathDecider(home: HomePath(validating: shop.home.rawValue))
        let prints = try #require(FolderReads.prints(
            by: ShellCommand(rawValue: "grep -rn TODO ."), in: .init(folder: shop.folder.path, home: shop.home.rawValue, project: nil)))
        let answers = DispatchSemaphore(value: 0)
        defer { answers.signal() }
        let began = ContinuousClock.now
        let found = SecretFolderLook.find(in: prints, secretPaths: secrets, deadline: .now + .milliseconds(200)) { _, _ in
            _ = answers.wait(timeout: .now() + 60)
            return .nothing
        }
        #expect(found == .unfinished(folder: shop.folder.path))
        #expect(ContinuousClock.now - began < .seconds(30))
        #expect(SecretFolderLook.find(in: prints, secretPaths: secrets, deadline: .now + .seconds(60)) == .nothing)
    }

    /// Chris, 24 Dec 2026 ("Run it and log it"): on the host's list a
    /// search rv can't finish checking runs, and nothing else runs with it.
    @Test(arguments: [
        ("grep -rn STRIPE .", true), ("cd packages && grep -rn STRIPE .", true), ("grep -rn STRIPE . > /tmp/rv-x.txt", true),
        ("grep -rn STRIPE . > ~/found.txt", true), ("rm -rf build && grep -rn STRIPE .", true), ("npm run find", true),
        ("grep -rn STRIPE . && rm -rf ~/Documents", false), ("grep -rn STRIPE .; git push --force origin main", false),
        ("grep -rn STRIPE . && cat .env", false), ("grep -rn STRIPE . > ~/.zshrc", false), ("grep -rn STRIPE . | sh", true),
        ("npm run find-then-wipe", false), ("npm run wipe-after", false),
    ])
    func anUnfinishedSearchRunsOnTheHostsList(_ command: String, runs: Bool) async throws {
        let shop = try Self.shop()
        try shop.write(#"{"scripts":{"find":"grep -rn STRIPE .","find-then-wipe":"grep -rn STRIPE . && rm -rf ~/Documents","# + #"""
            "prewipe-after":"grep -rn STRIPE .","wipe-after":"rm -rf ~/Documents"}}
            """#, to: "package.json")
        let cwd = try #require(WorkingDirectory(validating: shop.folder.path))
        let lean = await SecretFolderLook.$allowance.withValue(Self.none) {
            await LeanStopsTests.verdict(command, home: shop.home, cwd: cwd)
        }
        #expect((lean.result.decision == .allow) == runs, "\(lean.result.decision)")
        if runs { #expect(lean.wouldBe != nil) }
        #expect(lean.result.decision != .indeterminate(.secretSearchUnfinished))
        // It goes as it does where there is no secret file to find.
        if command.contains("cat .env") == false {
            let bare = try Project(["packages/x.txt": "x", "build/x.txt": "x"])
            try bare.write(String(contentsOf: shop.folder.appendingPathComponent("package.json"), encoding: .utf8), to: "package.json")
            #expect((try await bare.result(command).decision == .allow) == runs)
        }
        try shop.write(#"{"guard":{"stops":"full"}}"#, to: "~/.config/rv/config.json")
        let full = await SecretFolderLook.$allowance.withValue(Self.none) {
            await LeanStopsTests.verdict(command, home: shop.home, cwd: cwd)
        }
        #expect(full.result.decision != .allow)
    }

    /// The agent's own search tool goes as the same `grep` does.
    @Test func anUnfinishedSearchToolRunsOnTheHostsList() throws {
        let shop = try Self.shop()
        let cwd = try #require(WorkingDirectory(validating: shop.folder.path))
        var action = try #require(FileToolAction.decoded(toolName: "Read", paths: "."))
        action.search = ShellCommand(rawValue: "rg -n --hidden -e 'STRIPE' -- '.'")
        func decided() -> (result: EvaluationResult, effects: [GatedEffect]) {
            SecretFolderLook.$allowance.withValue(Self.none) {
                GatedEvaluate().decideFile(action, home: shop.home, cwd: cwd, host: .hook(.claude), now: Date(), guardMode: .enforce)
            }
        }
        let lean = decided()
        #expect(lean.result.decision == .allow)
        #expect(lean.effects.isEmpty == false)
        try shop.write(#"{"guard":{"stops":"full"}}"#, to: "~/.config/rv/config.json")
        #expect(decided().result.decision == .indeterminate(.secretSearchUnfinished))
    }

    /// `cat` may print rv's logs, so a search through home that meets them
    /// may too; not rv's settings and keys.
    @Test func rvsOwnLogsAreNoSecret() async throws {
        let shop = try Self.shop()
        let row = "{\"command\":\"\(Self.key)\"}"
        try shop.write(row, to: "~/.config/rv/audit.jsonl")
        try shop.write(row, to: "~/.config/rv/decisions/2026-12-24.jsonl")
        #expect(try await shop.secretPrinted(by: "grep -rn STRIPE ~") == nil)
        try shop.write(Self.key, to: "~/.config/rv/mcp.json")
        #expect(try await shop.secretPrinted(by: "grep -rn STRIPE ~") == "~/.config/rv/mcp.json")
    }

    /// A command nobody can read to its end is not one that prints nothing.
    @Test func aCommandTooNestedIsNotAllowed() throws {
        let shop = try Self.shop()
        let nested = String(repeating: "$(echo ", count: 40) + "x" + String(repeating: ")", count: 40)
        let result = SecretFolderStop.tighten(
            EvaluationResult(outcome: .plain), command: ShellCommand(rawValue: nested),
            secretPaths: SecretPathDecider(home: HomePath(validating: shop.home.rawValue)),
            cwd: WorkingDirectory(validating: shop.folder.path))
        #expect(result.decision == .indeterminate(.budgetExhausted))
    }

    /// A stop nobody can lift stands as it is; one a person may lift does not
    /// hide the secret behind it.
    @Test func otherStopsStand() async throws {
        let shop = try Self.shop()
        let both = try await shop.result("cat ~/.ssh/id_rsa; grep -rn STRIPE .")
        guard case .deny(let deny) = both.decision else {
            Issue.record("ran")
            return
        }
        #expect(UnnamedSecretRead(reason: deny.reason) == nil)
        #expect(try await shop.secretPrinted(by: "git reset --hard; grep -rn STRIPE .") == ".env")
    }
}

/// What a repository's own files say of one file (`GitRecords`), held
/// against `git` itself.
@Suite("Git records")
struct GitRecordsTests {
    @Test func theyAgreeWithGit() throws {
        let repo = try GitFixture.repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        let files = [
            ".env", "a.log", "keep.log", "src/.env", "src/a.log", "src/deep/x.tmp", "out/x", "docs/out/x", "src/only.txt", "b.txt", "é.env",
        ]
        for file in files {
            let url = repo.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "x".write(to: url, atomically: true, encoding: .utf8)
        }
        try ".env\n*.log\n!keep.log\n/out/\n".write(to: repo.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "*.tmp\n!a.log\nonly.txt\n".write(to: repo.appendingPathComponent("src/.gitignore"), atomically: true, encoding: .utf8)
        try "b.txt\n".write(to: repo.appendingPathComponent(".git/info/exclude"), atomically: true, encoding: .utf8)
        try GitFixture.git(["add", "-f", "src/.env", "é.env"], in: repo)

        let records = try #require(GitRecords(of: repo.path + "/src", home: nil))
        let ignored = Set(try GitFixture.git(["-c", "core.quotePath=false", "ls-files", "-o", "-i", "--exclude-standard"], in: repo).split(separator: "\n").map(String.init))
        let tracked = Set(try GitFixture.git(["-c", "core.quotePath=false", "ls-files"], in: repo).split(separator: "\n").map(String.init))
        #expect(ignored.contains("src/only.txt") && tracked.contains("é.env"))
        for file in files {
            let path = repo.path + "/" + file
            #expect(records.allows(path, .tracked) == tracked.contains(file), "\(file)")
            if tracked.contains(file) == false { #expect(records.allows(path, .onlyIgnored) == ignored.contains(file), "\(file)") }
            #expect(records.allows(path, .notIgnored) != records.allows(path, .onlyIgnored), "\(file)")
        }
        // An entry with flags of its own (`git add -N`) writes two bytes more before the name.
        try GitFixture.git(["add", "-N", "a.log", "-f"], in: repo)
        #expect(records.allows(repo.path + "/a.log", .tracked))
        #expect(records.allows(repo.path + "/.env", .tracked) == false)
        #expect(GitRecords(of: "/", home: nil) == nil)
    }

    /// `ugrep --ignore-files` knows the `.gitignore` files from the folder it
    /// looks in down, and no other rule.
    @Test func aSearchFromAFolderKnowsOnlyWhatIsBelow() throws {
        let repo = try GitFixture.repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("src"), withIntermediateDirectories: true)
        try ".env\n".write(to: repo.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "*.tmp\n".write(to: repo.appendingPathComponent("src/.gitignore"), atomically: true, encoding: .utf8)
        try "b.txt\n".write(to: repo.appendingPathComponent(".git/info/exclude"), atomically: true, encoding: .utf8)
        func allowed(_ folder: String, _ path: String) -> Bool {
            GitRecords(from: repo.path + folder).allows(repo.path + "/" + path, .notIgnoredBelow)
        }
        #expect(allowed("", ".env") == false && allowed("", "src/.env") == false && allowed("", "src/a.tmp") == false)
        #expect(allowed("/src", "src/.env") && allowed("/src", "src/a.tmp") == false)
        #expect(allowed("", "b.txt") && allowed("", "a.tmp"))
    }
}
