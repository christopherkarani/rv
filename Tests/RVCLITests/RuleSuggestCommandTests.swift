import ArgumentParser
import Foundation
import Testing
import RVDomain
import RVEngine
import RVHistory
import RVPolicy
import RVService
import RVTheme
@testable import RVCLI

/// `rv rule suggest` end to end over a fake decision log in a temp HOME.
@Suite("rv rule suggest")
struct RuleSuggestCommandTests {
    static let app = "~/code/app"

    static func seed(_ home: HomeDirectory, _ records: [DecisionRecord]) {
        let log = DecisionLog(configDirectory: RVPolicyPaths.configDirectory(home: home))
        for record in records { log.append(record, now: Date(), prunes: false) }
    }

    static func row(
        _ command: String, verdict: DecisionVerdict = .allowed, rule: String = "core.git:reset-hard",
        wouldBe: DecisionWouldBe? = nil, override: DecisionOverride? = nil
    ) -> DecisionRecord {
        DecisionRecord(
            time: Date().addingTimeInterval(-3600), verdict: verdict, host: .hook(.claude), tool: .bash,
            command: command, cwd: app, rule: verdict == .allowed ? nil : rule, wouldBe: wouldBe, override: override)
    }

    /// The rule rv really stops `command` under, every pack on.
    static func liveRule(_ command: String) -> String {
        guard let live = CommandReading.allPacks(), case .deny(let deny) = live.evaluate(command).decision else { return "" }
        return deny.ruleID.rawValue
    }

    static func unlocked(_ command: String) -> DecisionRecord {
        let rule = liveRule(command)
        return row(command, rule: rule, override: DecisionOverride(kind: .allowOnce, rule: rule))
    }

    static func run(
        _ home: HomeDirectory, _ args: [String] = [], environment: [String: String] = [:], tty: Bool = false
    ) async throws -> (stdout: String, exit: Int32) {
        let out = CLIOutputCapture()
        var exit: Int32 = 0
        try await withCLIProcess(
            home: home, environment: environment, stdinIsTTY: tty, stdoutIsTTY: tty,
            workspacePath: home.rawValue, output: out
        ) {
            do {
                var command = try RuleSuggest.parse(args)
                try await command.run()
            } catch let code as ExitCode {
                exit = code.rawValue
            }
        }
        return (out.stdout, exit)
    }

    static var week: [DecisionRecord] {
        Array(repeating: row("git push --force origin fix/login", verdict: .denied, rule: liveRule("git push --force origin fix/login")), count: 5)
            + Array(repeating: unlocked("git push --force origin fix/login"), count: 4)
            + Array(repeating: row(
                "git push --force origin main",
                wouldBe: DecisionWouldBe(verdict: .denied, rule: "core.git:push-force-long")), count: 3)
    }

    @Test func registeredUnderRule() {
        #expect(RuleCommand.configuration.subcommands.contains { $0 == RuleSuggest.self })
    }

    @Test func listsEachSuggestionWithItsEvidenceAndOneCommand() async throws {
        let home = try isolatedHome()
        Self.seed(home, Self.week)
        let result = try await Self.run(home)
        #expect(result.exit == 0)
        #expect(result.stdout == """

              ◆ Suggested from your last 7 days

              ✓ allow exactly git push --force origin fix/login
                rv's log shows 4 unlocks this week in ~/code/app. It was stopped 5×.
                Only this exact command, only in this folder.
                → rv allowlist add-command "git push --force origin fix/login" --workspace "~/code/app" --reason "unlocked 4 times this week in ~/code/app"

              ✕ never git push --force → main
                Watch mode let git push --force origin main run; guarding would have stopped it 3× this week in ~/code/app (claude).
                → rv rule "never force-push to main"

              Nothing changes until you run one. A stricter rule saves at once; an allow asks for Touch ID or your password.

            """)
    }

    /// Reading applies nothing: no allowlist, no policy file, no proposal.
    @Test func suggestingChangesNothing() async throws {
        let home = try isolatedHome()
        Self.seed(home, Self.week)
        let config = RVPolicyPaths.configDirectory(home: home)
        let before = try FileManager.default.contentsOfDirectory(atPath: config.path).sorted()
        _ = try await Self.run(home)
        _ = try await Self.run(home, ["--json"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: config.path).sorted() == before)
        #expect(try PolicyWorkspace(home: home).loadMachineDocument().rules.isEmpty)
    }

    @Test func onlyTheLeadingGlyphIsColouredAtATTY() async throws {
        let home = try isolatedHome()
        Self.seed(home, Self.week)
        let painted = RuleSuggestText.render(
            RuleSuggestRun.suggestions(home: home, workspace: URL(fileURLWithPath: home.rawValue), now: Date()),
            palette: Palette(for: ColorCapability(colorsEnabled: true)))
        let ink = Palette(for: ColorCapability(colorsEnabled: true))
        #expect(painted.contains("  \(ink.allow)✓\(ink.reset) allow exactly git push --force origin fix/login\n"))
        #expect(painted.contains("  \(ink.deny)✕\(ink.reset) never "))
        // Escapes appear only around the three glyphs.
        #expect(painted.components(separatedBy: "\u{1B}[").count - 1 == 6)
    }

    @Test(arguments: [["NO_COLOR": "1"], ["TERM": "dumb"], ["CI": "true"]])
    func plainUnderNoColourDumbOrCI(environment: [String: String]) async throws {
        let home = try isolatedHome()
        Self.seed(home, Self.week)
        let result = try await Self.run(home, environment: environment, tty: true)
        #expect(result.stdout.contains("\u{1B}") == false)
        #expect(result.stdout.contains("✓ allow exactly"))
    }

    @Test func pipedIsPlain() async throws {
        let home = try isolatedHome()
        Self.seed(home, Self.week)
        #expect(try await Self.run(home).stdout.contains("\u{1B}") == false)
    }

    @Test func aQuietWeekSaysSoInOneLine() async throws {
        let home = try isolatedHome()
        Self.seed(home, [Self.row("git status")])
        #expect(try await Self.run(home).stdout == "  ◆ Nothing to suggest from your last 7 days.\n")
    }

    @Test func noLogYetSaysSo() async throws {
        let home = try isolatedHome()
        let result = try await Self.run(home)
        #expect(result.exit == 0)
        #expect(result.stdout.contains("no decision log to read yet"))
    }

    /// The command shown is the one the log keeps, through the display
    /// escape; a secret on the line is redacted and never offered.
    @Test func secretsAreNeverPrintedOrOffered() async throws {
        let home = try isolatedHome()
        let secret = "ghp_0123456789abcdefghijklmnopqrstuvwxyzAB"
        Self.seed(home, Array(repeating: Self.unlocked("git push https://x:\(secret)@github.com/o/r main"), count: 6))
        let text = try await Self.run(home).stdout
        let json = try await Self.run(home, ["--json"]).stdout
        #expect(text.contains(secret) == false && json.contains(secret) == false)
        #expect(text == "  ◆ Nothing to suggest from your last 7 days.\n")
    }

    @Test func jsonListsTheSameSuggestions() async throws {
        let home = try isolatedHome()
        Self.seed(home, Self.week)
        let json = try await Self.run(home, ["--json"]).stdout
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(object["log_read"] as? Bool == true)
        let rows = try #require(object["suggestions"] as? [[String: Any]])
        #expect(rows.map { $0["kind"] as? String } == ["allow_exactly", "never"])
        #expect(rows.first?["owner_unlocked"] as? Int == 4)
        #expect((rows.first?["apply"] as? String)?.hasPrefix("rv allowlist add-command ") == true)
        #expect(rows.last?["apply"] as? String == #"rv rule "never force-push to main""#)
    }

    /// Only plain path characters reach `--reason`; anything else and the
    /// folder is left out.
    @Test func theReasonKeepsOnlyAPlainFolder() {
        let plain = RuleSuggestion.Allow(command: "git clean -fd", folder: "~/code/my app_2.x", ownerAllowed: 3, stopped: 0)
        #expect(RuleSuggestText.applyCommand(plain).hasSuffix(
            #"--workspace "~/code/my app_2.x" --reason "unlocked 3 times this week in ~/code/my app_2.x""#))
        for folder in ["~/code/$(id)", "~/a\"b", "~/a`b`", "~/a!b", "~/café", "~/a;b"] {
            let odd = RuleSuggestion.Allow(command: "git clean -fd", folder: folder, ownerAllowed: 3, stopped: 0)
            #expect(RuleSuggestText.applyCommand(odd).hasSuffix(#" --here --reason "unlocked 3 times this week""#), "\(folder)")
        }
    }

    /// The owner's prompt for an exact-command exception names the command,
    /// escaped like allow-once's, with credentials redacted, and is refused
    /// when it cannot be shown whole.
    @Test func theOwnersPromptNamesTheExactCommand() throws {
        let summary = try #require(AllowlistCommandPromptText.summary(command: "git reset --hard origin/main"))
        #expect(summary == #"add an allowlist exception for exactly "git reset --hard origin/main" in every folder"#)
        let scoped = try #require(AllowlistCommandPromptText.summary(command: "git clean -fd", workspace: "/Users/ann/code/app"))
        #expect(scoped == #"add an allowlist exception for exactly "git clean -fd" only in /Users/ann/code/app"#)
        let tricky = try #require(AllowlistCommandPromptText.summary(command: "git push \"x\" ma\u{202E}in"))
        #expect(tricky.contains(#"\"x\""#) && tricky.contains("\\u202e"))
        let secret = try #require(AllowlistCommandPromptText.summary(command: "git push https://bob:hunter2hunter2@example.com main"))
        #expect(secret.contains("hunter2") == false)
        #expect(AllowlistCommandPromptText.summary(command: "git status " + String(repeating: "a", count: 400)) == nil)
    }

    /// `--workspace` resolves symlinks and writes the repo root; `/` and a
    /// folder that does not resolve are refused.
    @Test func addCommandWorkspaceIsResolvedAndWritten() async throws {
        let home = try isolatedHome()
        let repo = URL(fileURLWithPath: home.rawValue).appendingPathComponent("code/app")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let link = URL(fileURLWithPath: home.rawValue).appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: repo)
        func add(_ args: [String]) async throws -> Int32 {
            var exit: Int32 = 0
            try await withCLIProcess(
                home: home, stdinIsTTY: true, stdoutIsTTY: true, workspacePath: home.rawValue,
                ownerAuthOutcome: .authenticated, output: CLIOutputCapture()
            ) {
                do {
                    var command = try AllowlistAddCommand.parse(args)
                    try await command.run()
                } catch let code as ExitCode { exit = code.rawValue }
            }
            return exit
        }
        #expect(try await add(["git clean -fd", "--workspace", link.path, "--reason", "r"]) == 0)
        #expect(try await add(["git clean -fd", "--workspace", "/", "--reason", "r"]) != 0)
        #expect(try await add(["git clean -fd", "--workspace", home.rawValue, "--reason", "r"]) != 0)
        #expect(try await add(["git clean -fd", "--workspace", "/tmp", "--reason", "r"]) != 0)
        #expect(try await add(["git clean -fd", "--workspace", home.rawValue + "/missing", "--reason", "r"]) != 0)
        let loaded = AllowlistStore(baseDirectory: RVPolicyPaths.configDirectory(home: home))
            .loadForValidate(workspacePath: home.rawValue)
        guard case .ok(let rows) = loaded else {
            Issue.record("allowlist did not load: \(loaded)")
            return
        }
        #expect(rows.count == 1)
        #expect(rows.first?.workspace == AllowlistWorkspace.canonical(repo.path))
        #expect(rows.first?.workspace?.hasSuffix("/code/app") == true)
    }

    /// A scoped entry covers a suggestion only for a folder inside its repo.
    @Test func aScopedEntryCoversOnlyItsOwnRepo() async throws {
        let home = try isolatedHome()
        let app = URL(fileURLWithPath: home.rawValue).appendingPathComponent("code/app")
        let other = URL(fileURLWithPath: home.rawValue).appendingPathComponent("code/other")
        for folder in [app, other] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        Self.seed(home, Self.week)
        let command = "git push --force origin fix/login"
        let shell = ShellCommand(rawValue: command)
        func entry(_ root: URL) -> AllowlistEntry {
            AllowlistEntry(
                selector: .exactCommand(EvaluationWorld.matchingView(of: shell)), reason: "r", addedAt: Date(),
                workspace: AllowlistWorkspace.canonical(root.path))
        }
        let store = AllowlistStore(baseDirectory: RVPolicyPaths.configDirectory(home: home))
        try store.pin(entry(other))
        #expect(try await Self.run(home).stdout.contains("allow exactly \(command)"))
        try store.pin(entry(app))
        #expect(try await Self.run(home).stdout.contains("allow exactly") == false)
    }

    /// The loosen it prints goes through F2/F4's owner path: from an agent
    /// (no terminal) the very command becomes a proposal and nothing is
    /// allowed.
    @Test func theSuggestedAllowIsTheOwnersFromAnAgentItIsOnlyAProposal() async throws {
        let home = try isolatedHome()
        let out = CLIOutputCapture()
        try await withCLIProcess(home: home, stdinIsTTY: false, stdoutIsTTY: false, workspacePath: home.rawValue, output: out) {
            var command = try AllowlistAddCommand.parse([
                "git reset --hard origin/main", "--reason", "unlocked 4 times this week in ~/code/app",
            ])
            do { try await command.run() } catch is ExitCode {}
        }
        let entries = AllowlistStore(baseDirectory: RVPolicyPaths.configDirectory(home: home))
            .loadForValidate(workspacePath: home.rawValue)
        if case .ok(let rows) = entries { #expect(rows.isEmpty) }
    }
}
