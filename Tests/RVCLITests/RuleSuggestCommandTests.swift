import ArgumentParser
import Foundation
import Testing
import RVDomain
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

    static func unlocked(_ command: String, rule: String = "core.git:reset-hard") -> DecisionRecord {
        row(command, override: DecisionOverride(kind: .allowOnce, rule: rule))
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
        Array(repeating: row("git reset --hard origin/main", verdict: .denied), count: 5)
            + Array(repeating: unlocked("git reset --hard origin/main"), count: 4)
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

              ✓ allow exactly git reset --hard origin/main
                You unlocked it 4× this week in ~/code/app. It was stopped 5×.
                Only this exact command; an exception applies in every folder.
                → rv allowlist add-command "git reset --hard origin/main" --reason "unlocked 4 times this week in ~/code/app"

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
        #expect(painted.contains("  \(ink.allow)✓\(ink.reset) allow exactly git reset --hard origin/main\n"))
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
