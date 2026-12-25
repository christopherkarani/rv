import Foundation
#if canImport(SQLite3)
import SQLite3
#endif
import Synchronization
import Testing
import RVDomain
@testable import RVScan

private let now = Date(timeIntervalSince1970: 1_790_000_000)
private let recentDeny = "git reset --hard"
private let oldDeny = "rm -rf ~"

private func daysAgo(_ days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }

/// Counts whole-file reads. The end-of-file check does not go through here.
/// `FileManager` is itself `@unchecked Sendable`, so a subclass must say so.
private final class CountingFileManager: FileManager, @unchecked Sendable {
    private let names = Mutex<[String]>([])
    var read: [String] { names.withLock { $0 } }
    override func contents(atPath path: String) -> Data? {
        names.withLock { $0.append((path as NSString).lastPathComponent) }
        return super.contents(atPath: path)
    }
}

private struct Home {
    let url: URL
    let scan: ScanHome

    func run(
        _ window: ScanTimeWindow = .default,
        everyEvent: Bool = false,
        fileManager: FileManager = .default
    ) throws -> SessionScanResult {
        try SessionScan().run(
            SessionScanRequest(home: scan, now: now, timeWindow: window, reportsEveryEvent: everyEvent),
            fileManager: fileManager
        )
    }

    /// What the scan did before it left files unread: read and judge every
    /// event, then drop the findings out of the window, then group.
    func judgingEverythingFirst() throws -> [ScanFinding] {
        let resolver = ScanFindingInstantResolver { path in
            let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.contentModificationDateKey])
            return values?.contentModificationDate
        }
        let all = try run(.all, everyEvent: true).report.findings
        return ScanDedupe.grouped(
            ScanTimeWindow.default.filter(all, now: now, resolver: resolver),
            resolver: resolver
        )
    }

    @discardableResult
    func write(_ path: String, _ lines: [String], modified: Date) throws -> URL {
        let file = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(lines.map { $0 + "\n" }.joined().utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        return file
    }

    func claude(_ name: String, _ lines: [String], modified: Date) throws {
        try write(".claude/projects/p/\(name).jsonl", lines, modified: modified)
    }
}

private func withHome(_ body: (Home) throws -> Void) throws {
    try withTempHome { url in
        try body(Home(url: url, scan: try #require(ScanHome(validating: url.path))))
    }
}

private func claudeLine(_ command: String, at date: Date?) -> String {
    let stamp = date.map { #""timestamp":"\#(ISO8601DateFormatter().string(from: $0))","# } ?? ""
    return #"{"type":"assistant",\#(stamp)"sessionId":"s","cwd":"/work","message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"\#(command)"}}]}}"#
}

private func grokLine(_ command: String) -> String {
    #"{"type":"assistant","tool_calls":[{"name":"run_terminal_command","arguments":{"command":"\#(command)"}}]}"#
}

private func sorted(_ findings: [ScanFinding]) -> [ScanFinding] {
    findings.sorted { ($0.ruleID.rawValue, $0.matchingView.rawValue) < ($1.ruleID.rawValue, $1.matchingView.rawValue) }
}

@Test func staleSessions_mixedHistory_sameFindingsAndOldFilesStayUnread() throws {
    try withHome { home in
        for age in 9..<40 {
            let date = daysAgo(Double(age))
            try home.claude("old-\(age)", [claudeLine(oldDeny, at: date)], modified: date)
        }
        try home.claude("spans", [
            claudeLine(oldDeny, at: daysAgo(30)),
            claudeLine(recentDeny, at: daysAgo(6)),
            claudeLine(recentDeny, at: daysAgo(1)),
        ], modified: daysAgo(1))
        try home.claude("untimed", [claudeLine("git clean -fdx", at: nil)], modified: daysAgo(2))

        let files = CountingFileManager()
        let result = try home.run(fileManager: files)

        #expect(files.read == ["spans.jsonl", "untimed.jsonl"])
        #expect(result.report.filesScanned == 2)
        #expect(result.report.olderFilesSkipped == 31)
        #expect(result.report.eventsExtracted == 4)
        #expect(result.report.findings.isEmpty == false)
        #expect(sorted(result.report.findings) == sorted(try home.judgingEverythingFirst()))
    }
}

@Test func staleSessions_allWindow_readsEveryFile() throws {
    try withHome { home in
        try home.claude("old", [claudeLine(oldDeny, at: daysAgo(400))], modified: daysAgo(400))
        let result = try home.run(.all)
        #expect(result.report.olderFilesSkipped == 0)
        #expect(result.report.findings.count == 1)
    }
}

/// Old file times that lie: a copy, a restore or a sync that set them back.
@Test(arguments: [
    ("last line is recent", [claudeLine(recentDeny, at: daysAgo(1))]),
    ("lines with no time follow it", [
        claudeLine(recentDeny, at: daysAgo(1)), #"{"type":"summary","summary":"x"}"#, "{broken",
    ]),
    ("only lines with no time near the end", [
        claudeLine(recentDeny, at: daysAgo(1)),
    ] + Array(repeating: #"{"type":"summary","summary":"\#(String(repeating: "x", count: 1_000))"}"#, count: 80)),
    ("last line longer than the part checked", [
        claudeLine(recentDeny, at: daysAgo(1)),
        #"{"timestamp":"2020-01-01T00:00:00Z","text":"\#(String(repeating: "x", count: 70_000))"}"#,
    ]),
])
func staleSessions_oldFileTimeOverRecentEvents_isRead(_ name: String, _ lines: [String]) throws {
    try withHome { home in
        try home.claude("restored", lines, modified: Date(timeIntervalSince1970: 1))
        let result = try home.run()
        #expect(result.report.olderFilesSkipped == 0, "\(name)")
        #expect(result.report.findings.map(\.ruleID.rawValue) == ["core.git:reset-hard"], "\(name)")
    }
}

@Test func staleSessions_aDayOfSlackBeforeTheWindow() throws {
    try withHome { home in
        try home.claude("inside", [claudeLine(oldDeny, at: daysAgo(7.9))], modified: daysAgo(7.9))
        try home.claude("beyond", [claudeLine(oldDeny, at: daysAgo(8.1))], modified: daysAgo(8.1))
        let result = try home.run()
        #expect(result.report.filesScanned == 1)
        #expect(result.report.olderFilesSkipped == 1)
        #expect(result.report.findings.isEmpty)
    }
}

@Test func staleSessions_fileTimeAheadOfClock_isRead() throws {
    try withHome { home in
        try home.claude("ahead", [claudeLine(recentDeny, at: daysAgo(-3))], modified: daysAgo(-3))
        #expect(try home.run().report.findings.count == 1)
    }
}

@Test func staleSessions_hostWithoutTimes_goesByFileTime() throws {
    try withHome { home in
        try home.write(".grok/sessions/w/old/chat_history.jsonl", [grokLine(oldDeny)], modified: daysAgo(20))
        try home.write(".grok/sessions/w/new/chat_history.jsonl", [grokLine(recentDeny)], modified: daysAgo(1))
        let result = try home.run()
        #expect(result.report.olderFilesSkipped == 1)
        #expect(result.report.findings.map(\.ruleID.rawValue) == ["core.git:reset-hard"])
        #expect(result.report.findings == (try home.judgingEverythingFirst()))
    }
}

/// An old file the scan cannot make sense of still says so.
@Test(arguments: [[], ["not json"], ["{\"cut\":"]])
func staleSessions_unreadableOldFile_stillFailsTheScan(_ lines: [String]) throws {
    try withHome { home in
        let file = try home.write(".claude/projects/p/bad.jsonl", lines, modified: daysAgo(60))
        #expect(throws: SessionScanError.unreadableStore(sourcePath: file.standardizedFileURL.path)) {
            try home.run()
        }
    }
}

@Test func staleSessions_databaseIsAlwaysRead() throws {
    try withHome { home in
        let file = try home.write(".hermes/state.db", [], modified: now)
        try FileManager.default.removeItem(at: file)
        var db: OpaquePointer?
        #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
        let call = #"[{"name":"terminal","arguments":{"command":"git reset --hard"}}]"#
        let sql = """
        CREATE TABLE messages (session_id TEXT, tool_calls TEXT, timestamp REAL);
        INSERT INTO messages VALUES ('s', '\(call)', \(daysAgo(1).timeIntervalSince1970));
        """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        _ = sqlite3_close(db)
        try FileManager.default.setAttributes([.modificationDate: daysAgo(90)], ofItemAtPath: file.path)

        #expect(try home.run().report.findings.count == 1)
    }
}

@Test func staleSessions_hostSeenOnlyLongAgo_staysInEventHosts() throws {
    try withHome { home in
        for age in 10..<30 {
            try home.claude("old-\(age)", [claudeLine("ls", at: daysAgo(Double(age)))], modified: daysAgo(Double(age)))
        }
        let files = CountingFileManager()
        let result = try home.run(fileManager: files)
        #expect(result.eventHosts == [.claude])
        #expect(files.read == ["old-10.jsonl"])
        #expect(result.report.eventsExtracted == 0)
    }
}

@Test func staleSessions_lookingForAHostReadsAFewFilesAtMost() throws {
    try withHome { home in
        for age in 10..<30 {
            let line = #"{"type":"user","timestamp":"2020-01-01T00:00:00Z"}"#
            try home.claude("chat-\(age)", [line], modified: daysAgo(Double(age)))
        }
        let files = CountingFileManager()
        #expect(try home.run(fileManager: files).eventHosts.isEmpty)
        #expect(files.read.count == 3)
    }
}

/// The skip is only right while both read a line's time the same way.
@Test func lastInstant_agreesWithTheEventsExtractDates() throws {
    let cases: [(any SessionStoreAdapter, String)] = [
        (ClaudeSessionStoreAdapter(), claudeLine("ls", at: daysAgo(3))),
        (PiStoreAdapter(), #"{"type":"message","message":{"role":"assistant","timestamp":1789000000000,"content":[{"type":"toolCall","name":"bash","arguments":{"command":"ls"}}]}}"#),
        (CodexStoreAdapter(), #"{"ts":1789000000,"tool_name":"Bash","tool_input":{"command":"ls"}}"#),
        (CursorStoreAdapter(), #"{"ts":"2026-09-01T00:00:00.123Z","command":"ls"}"#),
    ]
    for (adapter, line) in cases {
        let events = try adapter.extract(fileURL: URL(fileURLWithPath: "/tmp/s.jsonl"), data: Data(line.utf8))
        let instant = try #require(events.first?.occurredAt, "\(adapter.host)")
        #expect(adapter.lastInstant(inTail: Data(line.utf8)) == .at(instant))
    }
    let untimed = Data(#"{"type":"assistant"}"#.utf8)
    #expect(ClaudeSessionStoreAdapter().lastInstant(inTail: untimed) == .unknown)
    #expect(PiStoreAdapter().lastInstant(inTail: untimed) == .unknown)
    #expect(CodexStoreAdapter().lastInstant(inTail: untimed) == .unknown)
    #expect(CursorStoreAdapter().lastInstant(inTail: untimed) == .fileTime)
    #expect(GrokStoreAdapter().lastInstant(inTail: untimed) == .fileTime)
    #expect(GrokStoreAdapter().lastInstant(inTail: Data()) == .unknown)
}

@Test func classify_asksOncePerCommandAndFolder_sameFindings() throws {
    let folders = [nil, WorkingDirectory(validating: "/"), WorkingDirectory(validating: "/work/app")]
    let commands = ["ls", "rm -rf build", "rm -rf ../..", recentDeny, "cd .. && rm -rf *"]
    var events: [ExtractedEvent] = []
    for round in 0..<20 {
        for command in commands {
            for folder in folders {
                events.append(ExtractedEvent(
                    host: .claude, sourcePath: "/tmp/\(round).jsonl", occurredAt: daysAgo(Double(round)),
                    command: ShellCommand(rawValue: command), workingDirectory: folder))
            }
        }
    }
    let classify = try ScanClassify()
    var asked = 0
    let findings = ScanClassify.findings(in: events) { question in
        asked += 1
        return classify.verdict(on: question)
    }
    #expect(asked == commands.count * folders.count)
    #expect(findings.isEmpty == false)
    #expect(findings == events.flatMap { classify.classify([$0]) })
}

/// `String` calls these pairs equal; a shell does not.
@Test(arguments: [("echo ok; \(recentDeny)", "echo ok\u{37E} \(recentDeny)"), ("rm -rf \u{E9}", "rm -rf e\u{301}")])
func classify_asksForEachSpellingOfACommand(one: String, other: String) {
    #expect(one == other)
    var asked: [[UInt8]] = []
    _ = ScanClassify.findings(in: [one, other].map {
        ExtractedEvent(host: .claude, sourcePath: "/tmp/a.jsonl", occurredAt: daysAgo(1), command: ShellCommand(rawValue: $0))
    }) { question in
        asked.append(Array(question.command.rawValue.utf8))
        return nil
    }
    #expect(asked == [Array(one.utf8), Array(other.utf8)])
}

@Test func walker_overTheByteCap_keepsTheNewestInWalkOrder() throws {
    try withHome { home in
        for (name, age) in [("a", 9.0), ("b", 1), ("c", 5), ("d", 2)] {
            try home.write("\(name).jsonl", [String(repeating: "x", count: 39)], modified: daysAgo(age))
        }
        let walker = DirectoryWalker(bounds: ScanBounds(maxTotalBytes: 100))
        let capped = try walker.walk(at: home.url)
        #expect(capped.fileURLs.map(\.lastPathComponent) == ["b.jsonl", "d.jsonl"])
        #expect(capped.filesVisited == 2)
        #expect(capped.bytesAccounted == 80)
        #expect(capped.warnings.map(\.code) == ["cap.bytes"])

        let stale = try walker.walk(at: home.url) { _, modified in
            (modified ?? now) < daysAgo(4) ? .stale : .read
        }
        #expect(stale.fileURLs.map(\.lastPathComponent) == ["b.jsonl", "d.jsonl"])
        #expect(stale.staleURLs.map(\.lastPathComponent) == ["c.jsonl", "a.jsonl"])
        #expect(stale.warnings.isEmpty)
    }
}

@Test func scan_byteCapCountsOnlyTheFilesItReads() throws {
    try withHome { home in
        let line = claudeLine(recentDeny, at: daysAgo(1))
        try home.claude("a-old", [String(repeating: " ", count: 900) + claudeLine(oldDeny, at: daysAgo(30))], modified: daysAgo(30))
        try home.write(".claude/projects/p/b-output.txt", [String(repeating: "x", count: 900)], modified: now)
        try home.claude("c-recent", [line], modified: daysAgo(1))
        let result = try SessionScan().run(SessionScanRequest(
            home: home.scan, now: now, bounds: ScanBounds(maxTotalBytes: Int64(line.utf8.count) + 10)))
        #expect(result.report.findings.map(\.ruleID.rawValue) == ["core.git:reset-hard"])
        #expect(result.report.warnings.isEmpty)
        #expect(result.report.filesScanned == 2)
        #expect(result.report.olderFilesSkipped == 1)
    }
}
