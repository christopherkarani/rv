import ArgumentParser
import Foundation
import Testing
import RVDomain
import RVHistory
import RVPolicy
import RVPresentation
import RVTheme
@testable import RVCLI

/// `rv log`'s day board over a real decision log: every row read, each
/// sorted into ran / stopped / copy / would stop, rv's own checks apart.
@Suite("rv log day board command")
struct LogBoardCommandTests {
    static let now = LogCommandTests.now

    static func row(
        _ minutesAgo: Double, _ verdict: DecisionVerdict, _ command: String, session: String? = "cc8a1",
        rule: String? = nil, wouldBe: DecisionWouldBe? = nil, tag: String? = nil
    ) -> DecisionRecord {
        var record = DecisionRecord(time: now.addingTimeInterval(-minutesAgo * 60), verdict: verdict, host: .hook(.claude),
                                    tool: .bash, command: command, cwd: "/Users/chris/code/rv", rule: rule,
                                    session: session, wouldBe: wouldBe)
        record.tag = tag
        return record
    }

    @Test func eachRowIsSortedIntoWhatHappened() {
        let stop = LogBoardSource.activity(Self.row(1, .denied, "git reset --hard", rule: "core.git:reset-hard"),
                                           home: nil, observing: false)
        #expect(stop.kind == .stopped && stop.rule == "core.git:reset-hard")
        let ask = DecisionWouldBe(verdict: .denied, rule: "core.filesystem:rm-rf", ask: true)
        #expect(LogBoardSource.activity(Self.row(1, .allowed, "rm -rf x", wouldBe: ask), home: nil, observing: false).kind == .copied)
        #expect(LogBoardSource.activity(Self.row(1, .allowed, "rm -rf x", wouldBe: ask), home: nil, observing: true).kind == .wouldStop)
        let deny = DecisionWouldBe(verdict: .denied, rule: "core.git:push-force-long")
        #expect(LogBoardSource.activity(Self.row(1, .allowed, "git push -f", wouldBe: deny), home: nil, observing: true).kind == .wouldStop)
        let lean = DecisionWouldBe(verdict: .denied, rule: "builtin.action:out-of-repo-write", lean: true)
        #expect(LogBoardSource.activity(Self.row(1, .allowed, "touch /tmp/x", wouldBe: lean), home: nil, observing: false).kind == .ran)
        let judge = DecisionWouldBe(verdict: .denied, rule: "core.judge:laya-block")
        #expect(LogBoardSource.activity(Self.row(1, .allowed, "make", wouldBe: judge), home: nil, observing: false).kind == .ran)
        #expect(LogBoardSource.activity(Self.row(1, .allowed, "ls"), home: nil, observing: false).kind == .ran)
    }

    @Test func rvsOwnChecksAreMarked() {
        let proof = Self.row(1, .allowed, "rm -rf ~", session: HookProof.sessionPrefix + "abc",
                             wouldBe: DecisionWouldBe(verdict: .denied, rule: "core.filesystem:rm-rf-home"))
        #expect(LogBoardSource.isRVCheck(proof))
        #expect(LogBoardSource.isRVCheck(Self.row(1, .allowed, "echo rv-doctor-speed-check", session: nil)))
        #expect(LogBoardSource.isRVCheck(Self.row(1, .allowed, "true", tag: DecisionRecord.doctorTag)))
        #expect(LogBoardSource.isRVCheck(Self.row(1, .allowed, "git status")) == false)
    }

    @Test func boardReceiptAndOtherFromARealLog() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        let log = DecisionLog(configDirectory: RVPolicyPaths.configDirectory(home: home))
        for record in [
            Self.row(50, .allowed, "git status"),
            Self.row(40, .denied, "git reset --hard origin/main", rule: "core.git:reset-hard"),
            Self.row(30, .allowed, "rm -rf ~", session: HookProof.sessionPrefix + "p1",
                     wouldBe: DecisionWouldBe(verdict: .denied, rule: "core.filesystem:rm-rf-home")),
            Self.row(20, .allowed, "rm -rf /tmp/probe", session: nil,
                     wouldBe: DecisionWouldBe(verdict: .denied, rule: "core.filesystem:rm-rf-general")),
        ] { log.append(record, now: Self.now) }
        func run(_ word: String?) throws -> String? {
            try LogRun.boardOutput(home: home, run: word, all: false, palette: colorOffPalette, width: 90,
                                   now: Self.now, calendar: LogCommandTests.utc, observing: false)
        }
        let board = try #require(try run(nil))
        #expect(board.contains("#1"))
        #expect(board.contains("git reset --hard origin/main"))
        #expect(board.contains("Hidden: rv's own checks ×1 · 1 call with no agent run"))
        let receipt = try #require(try run("1"))
        #expect(receipt.contains("Ran         2 commands"))
        #expect(try #require(try run("cc8a")) == receipt)
        let other = try #require(try run("other"))
        #expect(other.contains("rm -rf /tmp/probe"))
        #expect(throws: LogRunNotFound.self) { try run("7") }
        #expect(LogRun.board(home: home, now: Self.now, calendar: .current)?.run(named: "1")?.session == "cc8a1")
    }

    /// `rv log other` is the same calls as rows, whatever goes with it.
    @Test(arguments: [["--json"], ["--all"], ["--host", "claude"], ["--rule", "core.filesystem"]])
    func otherWorksWithEveryFlag(flags: [String]) throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        let log = DecisionLog(configDirectory: RVPolicyPaths.configDirectory(home: home))
        for (command, session) in [("rm -rf /tmp/probe", nil), ("rm -rf /tmp/inrun", "otherwise-1")] as [(String, String?)] {
            log.append(DecisionRecord(time: Date().addingTimeInterval(-60), verdict: .denied, host: .hook(.claude), tool: .bash,
                                      command: command, cwd: "/w", rule: "core.filesystem:rm-rf-general", session: session), now: Date())
        }
        let output = CLIOutputCapture()
        try withCLIProcess(home: home, output: output) { try Log.parse(["other"] + flags).run() }
        #expect(output.stdout.contains("/tmp/probe") || output.stdout.contains("\\/tmp\\/probe"), "\(output.stdout)")
        #expect(output.stdout.contains("inrun") == false)
        let none = CLIOutputCapture()
        try withCLIProcess(home: home, output: none) { try Log.parse(["other", "--host", "codex"]).run() }
        #expect(none.stdout.contains("Nothing matches"))
    }

    /// `rv log 1` names the same run in every form, and two runs under one
    /// prefix are listed, not called missing.
    @Test func everyFormReadsTheSameWord() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        let log = DecisionLog(configDirectory: RVPolicyPaths.configDirectory(home: home))
        let now = Date()
        func row(_ ago: Double, _ verdict: DecisionVerdict, _ command: String, _ session: String, rule: String? = nil) -> DecisionRecord {
            DecisionRecord(time: now.addingTimeInterval(-ago), verdict: verdict, host: .hook(.claude), tool: .bash,
                           command: command, cwd: "/Users/chris/code/rv", rule: rule, session: session)
        }
        for record in [
            row(300, .denied, "git reset --hard", "41907c22", rule: "core.git:reset-hard"),
            row(200, .allowed, "git status", "41955aaa"),
            row(100, .denied, "git clean -fdx", "bfef173c", rule: "core.git:clean-force"),
        ] { log.append(record, now: now) }
        func run(_ args: [String]) throws -> (stdout: String, stderr: String) {
            let out = CLIOutputCapture()
            try withCLIProcess(home: home, output: out) {
                do { try Log.parse(args).run() } catch is ExitCode {}
            }
            return (out.stdout, out.stderr)
        }
        let json = try run(["1", "--json"])
        #expect(json.stdout.contains("git clean -fdx"), "\(json.stdout)\(json.stderr)")
        let filtered = try run(["3", "--rule", "core.git"])
        #expect(filtered.stdout.contains("git reset --hard"), "\(filtered.stdout)\(filtered.stderr)")
        let shared = try run(["419"])
        #expect(shared.stderr.contains("419 starts 2 runs"), "\(shared.stderr)")
        #expect(shared.stderr.contains("rv log 41907"), "\(shared.stderr)")
        let missing = try run(["zz9", "--json"])
        #expect(missing.stderr.contains("No run zz9"), "\(missing.stderr)")
        // A run on the board that stopped nothing is empty, not missing.
        let quiet = try run(["2", "--json"])
        #expect(quiet.stderr.isEmpty, "\(quiet.stderr)")
    }

    @Test func aSecretInAnOlderRowIsRedactedWhenPrinted() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        let log = DecisionLog(configDirectory: RVPolicyPaths.configDirectory(home: home))
        let secret = "curl -H 'Authorization: Bearer sk-live-4f9a8b7c6d5e' https://api.example.com/v1/charges"
        log.append(Self.row(5, .denied, secret, rule: "core.network:pipe-to-shell"), now: Self.now)
        for word in [nil, "1"] as [String?] {
            let text = try #require(try LogRun.boardOutput(home: home, run: word, all: false, palette: colorOffPalette,
                                                           width: 200, now: Self.now, calendar: LogCommandTests.utc))
            #expect(text.contains("curl"))
            #expect(text.contains("sk-live-4f9a8b7c6d5e") == false)
        }
    }

    @Test func noDecisionLogMeansTheOldList() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        #expect(try LogRun.boardOutput(home: home, run: nil, all: false, palette: colorOffPalette, width: 80, now: Self.now) == nil)
    }

    private func tempHome() throws -> HomeDirectory {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-log-board-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return try #require(HomeDirectory(validating: url.path))
    }
}
