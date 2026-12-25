import Foundation
#if canImport(SQLite3)
import SQLite3
#endif
import Testing
import RVDomain
@testable import RVScan

@Test func extractedEvent_commandIsShellCommand() {
    let event = ExtractedEvent(
        host: .claude,
        sourcePath: "/tmp/session.jsonl",
        occurredAt: Date(timeIntervalSince1970: 1_700_000_000),
        command: ShellCommand(rawValue: "git reset --hard")
    )
    #expect(event.command.rawValue == "git reset --hard")
    let boxed: any Sendable = event
    _ = boxed
}

@Test func scanFinding_lastSeenIsOptionalDate() {
    let occurred = Date(timeIntervalSince1970: 1_700_000_100)
    let lastSeen = Date(timeIntervalSince1970: 1_700_000_200)
    let finding = ScanFinding(
        host: .pi,
        sessionID: SessionID(validating: "s1"),
        sourcePath: "/tmp/session.jsonl",
        occurredAt: occurred,
        ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
        matchingView: MatchingView("git reset --hard"),
        count: 3,
        lastSeen: lastSeen
    )
    #expect(finding.lastSeen == lastSeen)
    #expect(finding.occurredAt == occurred)
    #expect(finding.count == 3)
    #expect(finding.packID == finding.ruleID.pack)
    #expect(finding.packID == .coreGit)
    #expect(ScanFinding(
        host: .grok,
        sourcePath: "/tmp/other.jsonl",
        ruleID: RuleID(pack: .coreFilesystem, pattern: "rm-rf"),
        matchingView: MatchingView("rm -rf /")
    ).lastSeen == nil)
}

@Test func scanReport_hasNoSetupNudgeField() {
    let report = ScanReport(
        findings: [],
        warnings: [ScanWarning(code: "cap.files", message: "Stopped after 3 files")],
        filesScanned: 3,
        eventsExtracted: 0
    )
    let labels = Set(Mirror(reflecting: report).children.compactMap(\.label))
    #expect(labels.contains("setupNudgeRecommended") == false)
    #expect(labels.contains("setupNudge") == false)
    #expect(labels.contains("setup_nudge") == false)
    #expect(labels.contains("eventHosts") == false)
    #expect(labels == ["findings", "warnings", "filesScanned", "olderFilesSkipped", "eventsExtracted"])
}

@Test func sessionScanResult_carriesReportAndEventHosts() {
    let report = ScanReport(filesScanned: 1, eventsExtracted: 2)
    let result = SessionScanResult(report: report, eventHosts: [.claude, .pi])
    #expect(result.report == report)
    #expect(result.eventHosts == [.claude, .pi])
    let labels = Set(Mirror(reflecting: result).children.compactMap(\.label))
    #expect(labels == ["report", "eventHosts"])
}

@Test func sessionScanRequest_nowIsInjectedDate() throws {
    let home = try #require(ScanHome(validating: "/tmp/rv-scan-home"))
    let now = Date(timeIntervalSince1970: 1_777_000_000)
    let request = SessionScanRequest(home: home, now: now, timeWindow: .lastDays(7))
    #expect(request.now == now)
    #expect(request.timeWindow == .lastDays(7))
    #expect(request.timeWindow == .default)
    #expect(request.includeGlobs.isEmpty)
    #expect(request.packIDs == dayOnePackIDs)
    let boxed: any Sendable = request
    _ = boxed
}

@Test func sessionScanRequest_storesTimeWindowOnly() throws {
    let home = try #require(ScanHome(validating: "/tmp/rv-scan-home"))
    let request = SessionScanRequest(
        home: home,
        now: Date(timeIntervalSince1970: 1),
        timeWindow: .all
    )
    let labels = Set(Mirror(reflecting: request).children.compactMap(\.label))
    #expect(labels.contains("days") == false)
    #expect(labels.contains("scanAll") == false)
    #expect(labels.contains("timeWindow"))
    #expect(request.timeWindow == .all)
    #expect(labels == [
        "home",
        "now",
        "rootPath",
        "includeGlobs",
        "hostFilter",
        "timeWindow",
        "packIDs",
        "reportsEveryEvent",
        "bounds",
    ])
}

@Test func sessionScanAdapters_matchScanRunHostOrder() {
    #expect(SessionScanAdapters.all.map(\.host) == [
        .claude, .pi, .grok, .opencode, .openclaw, .hermes, .codex, .cursor,
    ])
    #expect(SessionScanAdapters.adapters(for: .pi).map(\.host) == [.pi])
    #expect(SessionScanAdapters.adapters(for: .codex).map(\.host) == [.codex])
    #expect(SessionScanAdapters.adapters(for: .cursor).map(\.host) == [.cursor])
    #expect(SessionScanAdapters.adapters(for: nil).map(\.host) == SessionScanAdapters.all.map(\.host))
}

@Test func sessionScan_runNilRootPath_usesKnownHostRootsWithoutMissingRoot() throws {
    try withTempTree { root in
        let home = try #require(ScanHome(validating: root.path))
        let now = Date(timeIntervalSince1970: 1_777_000_000)
        let request = SessionScanRequest(home: home, now: now)
        #expect(request.rootPath == nil)
        let result = try SessionScan().run(request)
        #expect(result.report.findings.isEmpty)
        #expect(result.report.eventsExtracted == 0)
        #expect(result.eventHosts.isEmpty)
    }
}

@Test func sessionScan_runRootListingFailureThrows() throws {
    try withTempTree { root in
        try FileManager.default.setAttributes([.posixPermissions: 0o111], ofItemAtPath: root.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        }
        #expect(throws: (any Error).self) {
            try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        }

        let home = try #require(ScanHome(validating: root.path))
        let now = Date(timeIntervalSince1970: 1_777_000_000)
        let expected = URL(fileURLWithPath: root.path, isDirectory: true).standardizedFileURL.path
        #expect(throws: SessionScanError.listingFailed(expected)) {
            try SessionScan().run(SessionScanRequest(home: home, now: now, rootPath: root.path))
        }
    }
}

@Test func sessionScan_runMissingPathFailsClosed() throws {
    let home = try #require(ScanHome(validating: "/tmp/rv-scan-home"))
    let now = Date(timeIntervalSince1970: 1_777_000_000)
    let missing = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-scan-missing-\(UUID().uuidString)", isDirectory: true)
        .path
    let request = SessionScanRequest(home: home, now: now, rootPath: missing)
    #expect(throws: SessionScanError.pathNotFound(missing)) {
        try SessionScan().run(request)
    }
}

@Test func sessionScan_includeGlobsWithoutPath_throwsTypedError() throws {
    try withTempTree { homeURL in
        try installClaudeResetHard(into: homeURL)
        let home = try #require(ScanHome(validating: homeURL.path))
        let now = Date(timeIntervalSince1970: 1_777_000_000)
        #expect(throws: SessionScanError.includeGlobRequiresPath) {
            try SessionScan().run(
                SessionScanRequest(
                    home: home,
                    now: now,
                    includeGlobs: ["**/*.jsonl"],
                    timeWindow: .all
                )
            )
        }
    }
}

@Test func sessionScan_includeGlob_extractsUnrecognizedLayout() throws {
    try withTempTree { root in
        try FileManager.default.copyItem(
            at: try fixtureURL("grok/chat_history.jsonl"),
            to: root.appendingPathComponent("notes.txt")
        )
        let home = try #require(ScanHome(validating: "/tmp/rv-scan-unused-home"))
        let now = Date(timeIntervalSince1970: 1_777_000_000)
        let skipped = try SessionScan().run(
            SessionScanRequest(home: home, now: now, rootPath: root.path, timeWindow: .all)
        )
        #expect(skipped.report.findings.isEmpty)
        #expect(skipped.report.eventsExtracted == 0)

        let result = try SessionScan().run(
            SessionScanRequest(
                home: home,
                now: now,
                rootPath: root.path,
                includeGlobs: ["*.txt"],
                timeWindow: .all
            )
        )
        #expect(result.report.findings.contains { $0.ruleID.rawValue == "core.git:reset-hard" })
        #expect(result.eventHosts == [.grok])
    }
}

@Test func sessionScan_recognizedUnreadableOpenCodeStore_failsClosed() throws {
    try withTempTree { root in
        let db = root.appendingPathComponent("opencode.db")
        try Data().write(to: db, options: .atomic)
        let home = try #require(ScanHome(validating: "/tmp/rv-scan-unused-home"))
        let now = Date(timeIntervalSince1970: 1_777_000_000)
        let expected = db.standardizedFileURL.path
        #expect(throws: SessionScanError.unreadableStore(sourcePath: expected)) {
            try SessionScan().run(
                SessionScanRequest(home: home, now: now, rootPath: root.path, timeWindow: .all)
            )
        }
    }
}

@Test func sessionScan_recognizedPrepareFailedOpenCodeStore_mapsPrepareFailed() throws {
    try withTempTree { root in
        let db = root.appendingPathComponent("opencode.db")
        try writeSQLiteDatabase(at: db, sql: "CREATE TABLE other (id TEXT);")
        let home = try #require(ScanHome(validating: "/tmp/rv-scan-unused-home"))
        let now = Date(timeIntervalSince1970: 1_777_000_000)
        let expected = db.standardizedFileURL.path
        #expect(throws: SessionScanError.prepareFailed(sourcePath: expected)) {
            try SessionScan().run(
                SessionScanRequest(home: home, now: now, rootPath: root.path, timeWindow: .all)
            )
        }
    }
}

@Test func sessionScan_defaultTimeWindow_keepsRecentClaudeDeny() throws {
    try withTempTree { homeURL in
        try installClaudeResetHard(into: homeURL)
        let home = try #require(ScanHome(validating: homeURL.path))
        let now = Date(timeIntervalSince1970: 1_787_313_601)
        let result = try SessionScan().run(SessionScanRequest(home: home, now: now))
        #expect(result.report.findings.count == 1)
        #expect(result.report.findings.first?.ruleID.rawValue == "core.git:reset-hard")
    }
}

@Test func sessionScan_defaultTimeWindow_dropsOldClaudeDeny() throws {
    try withTempTree { homeURL in
        try installClaudeResetHard(into: homeURL)
        let home = try #require(ScanHome(validating: homeURL.path))
        let now = Date(timeIntervalSince1970: 1_787_918_402)
        let result = try SessionScan().run(SessionScanRequest(home: home, now: now))
        #expect(result.report.findings.isEmpty)
        #expect(result.report.eventsExtracted == 1)
        #expect(result.eventHosts == [.claude])
    }
}

@Test func sessionScan_runWalksPathWithoutCallingWallClock() throws {
    try withTempTree { root in
        try writeFile(root.appendingPathComponent("a.txt"), contents: "a")
        try writeFile(root.appendingPathComponent("b.txt"), contents: "b")
        let home = try #require(ScanHome(validating: root.path))
        let now = Date(timeIntervalSince1970: 0)
        let result = try SessionScan().run(
            SessionScanRequest(home: home, now: now, rootPath: root.path)
        )
        #expect(result.report.filesScanned == 2)
        #expect(result.report.findings.isEmpty)
        #expect(result.report.eventsExtracted == 0)
        #expect(now.timeIntervalSince1970 == 0)
    }
}

@Test func sessionScan_knownHostRoots_findsClaudeDenyInTempHome() throws {
    try withTempTree { homeURL in
        try installClaudeResetHard(into: homeURL)
        let home = try #require(ScanHome(validating: homeURL.path))
        let now = Date(timeIntervalSince1970: 1_777_000_000)
        let result = try SessionScan().run(
            SessionScanRequest(home: home, now: now, timeWindow: .all)
        )
        #expect(result.report.findings.count == 1)
        #expect(result.report.findings.first?.ruleID.rawValue == "core.git:reset-hard")
        #expect(result.report.eventsExtracted == 1)
        #expect(result.eventHosts == [.claude])
    }
}

@Test func sessionScan_knownHostRoots_doesNotReadOutsideRegisteredRoots() throws {
    try withTempTree { homeURL in
        try installClaudeResetHard(into: homeURL)
        let outside = homeURL.appendingPathComponent("outside-reset-hard.jsonl")
        let payload = """
        {"type":"assistant","sessionId":"x","message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"git reset --hard"}}]}}
        """
        try payload.write(to: outside, atomically: true, encoding: .utf8)

        let home = try #require(ScanHome(validating: homeURL.path))
        let now = Date(timeIntervalSince1970: 1_777_000_000)
        let result = try SessionScan().run(
            SessionScanRequest(home: home, now: now, timeWindow: .all)
        )

        #expect(result.report.findings.count == 1)
        #expect(result.report.findings.first?.sourcePath.contains("outside-reset-hard.jsonl") == false)
        #expect(result.report.findings.first?.sourcePath.contains(".claude/projects") == true)
    }
}

@Test func sessionScan_knownHostRoots_findsCodexDenyInTempHome() throws {
    try withTempTree { homeURL in
        try installCodexResetHard(into: homeURL)
        let home = try #require(ScanHome(validating: homeURL.path))
        let now = Date(timeIntervalSince1970: 1_777_000_000)
        let result = try SessionScan().run(
            SessionScanRequest(home: home, now: now, timeWindow: .all)
        )
        #expect(result.report.findings.count == 1)
        #expect(result.report.findings.first?.ruleID.rawValue == "core.git:reset-hard")
        #expect(result.eventHosts == [.codex])
    }
}

@Test func sessionScan_knownHostRoots_findsCursorDenyInTempHome() throws {
    try withTempTree { homeURL in
        try installCursorResetHard(into: homeURL)
        let home = try #require(ScanHome(validating: homeURL.path))
        let now = Date(timeIntervalSince1970: 1_777_000_000)
        let result = try SessionScan().run(
            SessionScanRequest(home: home, now: now, timeWindow: .all)
        )
        #expect(result.report.findings.count == 1)
        #expect(result.report.findings.first?.ruleID.rawValue == "core.git:reset-hard")
        #expect(result.eventHosts == [.cursor])
    }
}

@Test func sessionScan_hostFilterCodex_ignoresClaudeFixture() throws {
    try withTempTree { homeURL in
        try installClaudeResetHard(into: homeURL)
        try installCodexResetHard(into: homeURL)
        let home = try #require(ScanHome(validating: homeURL.path))
        let now = Date(timeIntervalSince1970: 1_777_000_000)
        let result = try SessionScan().run(
            SessionScanRequest(home: home, now: now, hostFilter: .codex, timeWindow: .all)
        )
        #expect(result.report.findings.allSatisfy { $0.host == .codex })
        #expect(result.report.findings.contains { $0.ruleID.rawValue == "core.git:reset-hard" })
        #expect(result.report.findings.contains { $0.host == .claude } == false)
        #expect(result.eventHosts == [.codex])
    }
}

@Test func sessionScan_hostFilterPi_ignoresClaudeFixture() throws {
    try withTempTree { homeURL in
        try installClaudeResetHard(into: homeURL)
        try installPiSession(into: homeURL)
        let home = try #require(ScanHome(validating: homeURL.path))
        let now = Date(timeIntervalSince1970: 1_777_000_000)
        let result = try SessionScan().run(
            SessionScanRequest(home: home, now: now, hostFilter: .pi, timeWindow: .all)
        )

        #expect(result.report.findings.allSatisfy { $0.host == .pi })
        #expect(result.report.findings.contains { $0.ruleID.rawValue == "core.git:reset-hard" })
        #expect(result.report.findings.contains { $0.host == .claude } == false)
        #expect(result.eventHosts == [.pi])
    }
}

@Test func sessionScan_allowOnlyClaudeEvents_stillRecordEventHost() throws {
    try withTempTree { homeURL in
        try installClaudeAllowStatus(into: homeURL)
        let home = try #require(ScanHome(validating: homeURL.path))
        let now = Date(timeIntervalSince1970: 1_777_000_000)
        let result = try SessionScan().run(
            SessionScanRequest(home: home, now: now, timeWindow: .all)
        )
        #expect(result.report.findings.isEmpty)
        #expect(result.report.eventsExtracted == 1)
        #expect(result.eventHosts == [.claude])
    }
}

@Test func sessionScan_explicitTree_findsKnownLayoutJsonl() throws {
    try withTempTree { root in
        let dest = root.appendingPathComponent("ac001-reset-hard.jsonl")
        try FileManager.default.copyItem(
            at: try fixtureURL("claude/projects/-tmp-rv-scan-fixture/ac001-reset-hard.jsonl"),
            to: dest
        )
        let home = try #require(ScanHome(validating: "/tmp/rv-scan-unused-home"))
        let now = Date(timeIntervalSince1970: 1_777_000_000)
        let result = try SessionScan().run(
            SessionScanRequest(home: home, now: now, rootPath: root.path, timeWindow: .all)
        )
        #expect(result.report.findings.count == 1)
        #expect(result.report.findings.first?.ruleID.rawValue == "core.git:reset-hard")
    }
}

@Test func sessionScan_dedupesDuplicateClaudeDenies() throws {
    try withTempTree { homeURL in
        try installClaudeResetHard(into: homeURL)
        let projects = homeURL
            .appendingPathComponent(".claude/projects/-tmp-rv-scan-fixture", isDirectory: true)
        try FileManager.default.copyItem(
            at: try fixtureURL("claude/projects/-tmp-rv-scan-fixture/ac001-reset-hard.jsonl"),
            to: projects.appendingPathComponent("dup-reset-hard.jsonl")
        )
        let home = try #require(ScanHome(validating: homeURL.path))
        let now = Date(timeIntervalSince1970: 1_777_000_000)
        let result = try SessionScan().run(
            SessionScanRequest(home: home, now: now, timeWindow: .all)
        )
        #expect(result.report.findings.count == 1)
        #expect(result.report.findings.first?.count == 2)
        #expect(result.report.eventsExtracted == 2)
    }
}

@Test func sessionScan_unknownPacks_throwsPacksUnavailable() throws {
    try withTempTree { root in
        let home = try #require(ScanHome(validating: root.path))
        let now = Date(timeIntervalSince1970: 1_777_000_000)
        #expect(throws: SessionScanError.packsUnavailable) {
            try SessionScan().run(
                SessionScanRequest(
                    home: home,
                    now: now,
                    rootPath: root.path,
                    packIDs: [PackID(unchecked: "no.such.pack")]
                )
            )
        }
    }
}

@Test func includeGlob_matchesBasenameAndRelativePath() {
    let root = URL(fileURLWithPath: "/tmp/rv-scan-glob", isDirectory: true)
    let nested = root.appendingPathComponent("nested/notes.txt")
    let top = root.appendingPathComponent("notes.txt")
    #expect(matchesIncludeGlob(fileURL: top, scanRoot: root, patterns: ["*.txt"]))
    #expect(matchesIncludeGlob(fileURL: nested, scanRoot: root, patterns: ["*.txt"]))
    #expect(matchesIncludeGlob(fileURL: nested, scanRoot: root, patterns: ["nested/*.txt"]))
    #expect(matchesIncludeGlob(fileURL: nested, scanRoot: root, patterns: ["*.jsonl"]) == false)
    #expect(matchesIncludeGlob(fileURL: top, scanRoot: root, patterns: []) == false)
}

@Test func sessionScan_typesAreSendable() throws {
    let home = try #require(ScanHome(validating: "/tmp/h"))
    let finding: any Sendable = ScanFinding(
        host: .opencode,
        sourcePath: "/tmp/s.jsonl",
        ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
        matchingView: MatchingView("git reset --hard"),
        lastSeen: Date(timeIntervalSince1970: 1)
    )
    let report: any Sendable = ScanReport()
    let request: any Sendable = SessionScanRequest(
        home: home,
        now: Date(timeIntervalSince1970: 2)
    )
    let scan: any Sendable = SessionScan()
    let result: any Sendable = SessionScanResult(report: ScanReport(), eventHosts: [])
    _ = (finding, report, request, scan, result)
}

@Test func sessionScan_sourcesDoNotImportForbiddenModules() throws {
    let scanRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Sources/RVScan", isDirectory: true)
    let names = [
        "SessionScan.swift",
        "SessionScanResult.swift",
        "SessionScanAdapters.swift",
        "IncludeGlob.swift",
    ]
    for name in names {
        let url = scanRoot.appendingPathComponent(name)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("import RVCLI") == false)
        #expect(text.contains("import RVTUI") == false)
        #expect(text.contains("import RVService") == false)
        #expect(text.contains("import RVHooks") == false)
        #expect(text.contains("import RVPolicy") == false)
        #expect(text.contains("EvaluateSession") == false)
        #expect(text.contains("GatedEvaluate") == false)
        #expect(text.contains("PolicyGate") == false)
        #expect(text.contains("Date()") == false)
    }
}

private func withTempTree(_ body: (URL) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-scan-session-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try body(root)
}

private func writeFile(_ url: URL, contents: String) throws {
    try Data(contents.utf8).write(to: url, options: .atomic)
}

private func installClaudeResetHard(into homeURL: URL) throws {
    let projects = homeURL
        .appendingPathComponent(".claude/projects/-tmp-rv-scan-fixture", isDirectory: true)
    try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
    try FileManager.default.copyItem(
        at: try fixtureURL("claude/projects/-tmp-rv-scan-fixture/ac001-reset-hard.jsonl"),
        to: projects.appendingPathComponent("ac001-reset-hard.jsonl")
    )
}

private func installClaudeAllowStatus(into homeURL: URL) throws {
    let projects = homeURL
        .appendingPathComponent(".claude/projects/-tmp-rv-scan-fixture", isDirectory: true)
    try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
    try FileManager.default.copyItem(
        at: try fixtureURL("claude/projects/-tmp-rv-scan-fixture/allow-status.jsonl"),
        to: projects.appendingPathComponent("allow-status.jsonl")
    )
}

private func installPiSession(into homeURL: URL) throws {
    let sessions = homeURL
        .appendingPathComponent(".pi/agent/sessions/--tmp--", isDirectory: true)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    try FileManager.default.copyItem(
        at: try fixtureURL("pi/session.jsonl"),
        to: sessions.appendingPathComponent("session.jsonl")
    )
}

private func installCodexResetHard(into homeURL: URL) throws {
    let sessions = homeURL
        .appendingPathComponent(".codex/sessions/fixture", isDirectory: true)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    try FileManager.default.copyItem(
        at: try fixtureURL("codex/bash-function-call.jsonl"),
        to: sessions.appendingPathComponent("rollout-bash.jsonl")
    )
}

private func installCursorResetHard(into homeURL: URL) throws {
    let transcripts = homeURL
        .appendingPathComponent(".cursor/projects/ws/agent-transcripts", isDirectory: true)
    try FileManager.default.createDirectory(at: transcripts, withIntermediateDirectories: true)
    try FileManager.default.copyItem(
        at: try fixtureURL("cursor/before-shell.jsonl"),
        to: transcripts.appendingPathComponent("sess.jsonl")
    )
}

private enum SessionScanSQLiteFixtureError: Error {
    case openFailed
    case execFailed
}

private func writeSQLiteDatabase(at url: URL, sql: String) throws {
    var db: OpaquePointer?
    guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
        throw SessionScanSQLiteFixtureError.openFailed
    }
    defer { _ = sqlite3_close(db) }
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
        throw SessionScanSQLiteFixtureError.execFailed
    }
}

private let openCodeTable = """
CREATE TABLE part (id TEXT PRIMARY KEY, message_id TEXT, session_id TEXT,
  time_created INTEGER, time_updated INTEGER, data TEXT);
"""

private let openCodeResetHardRow = """
INSERT INTO part VALUES ('p1', 'm1', 's1', 1, 1,
  '{"type":"tool","tool":"bash","state":{"input":{"command":"git reset --hard"}}}');
"""

/// Runs `body` while a WAL-mode opencode.db is open, as a running host
/// keeps it: `checkpointed` is in the main file, `live` only in the -wal.
private func withLiveOpenCodeStore(
    checkpointed: String, live: String, body: (URL) throws -> Void
) throws {
    try withTempTree { root in
        let url = root.appendingPathComponent("opencode.db")
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
            throw SessionScanSQLiteFixtureError.openFailed
        }
        defer { _ = sqlite3_close(db) }
        let sql = "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;" + checkpointed
            + "PRAGMA wal_checkpoint(TRUNCATE);" + live
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw SessionScanSQLiteFixtureError.execFailed
        }
        let wal = try Data(contentsOf: URL(fileURLWithPath: url.path + "-wal"))
        try #require(wal.isEmpty == false)
        try body(root)
    }
}

private func scanTree(_ root: URL) throws -> ScanReport {
    try SessionScan().run(SessionScanRequest(
        home: try #require(ScanHome(validating: "/tmp/rv-scan-unused-home")),
        now: Date(timeIntervalSince1970: 1_777_000_000),
        rootPath: root.path, timeWindow: .all)).report
}

@Test(arguments: [
    (openCodeTable, openCodeResetHardRow),
    // The table itself is still only in the -wal.
    ("", openCodeTable + openCodeResetHardRow),
    // More new pages than the main file has.
    (openCodeTable, "INSERT INTO part VALUES ('p0', 'm', 's', 1, 1, hex(zeroblob(40000)));" + openCodeResetHardRow),
])
func sessionScan_readsTheNewestRowsOfALiveDatabase(checkpointed: String, live: String) throws {
    try withLiveOpenCodeStore(checkpointed: checkpointed, live: live) { root in
        let report = try scanTree(root)
        #expect(report.findings.map(\.ruleID.rawValue) == ["core.git:reset-hard"])
        #expect(report.warnings.isEmpty)
    }
}

@Test func sessionScan_ignoresAnUnfinishedTransactionInTheWAL() throws {
    try withLiveOpenCodeStore(checkpointed: openCodeTable, live: openCodeResetHardRow) { root in
        // The last frame carries the commit; without all of it the
        // transaction never finished, and SQLite drops it too.
        let wal = root.appendingPathComponent("opencode.db-wal")
        let copy = root.appendingPathComponent("copy", isDirectory: true)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: root.appendingPathComponent("opencode.db"), to: copy.appendingPathComponent("opencode.db"))
        try Data(contentsOf: wal).dropLast().write(to: copy.appendingPathComponent("opencode.db-wal"))
        let report = try scanTree(copy)
        #expect(report.findings.isEmpty)
        #expect(report.warnings.isEmpty)
    }
}

@Test func sessionScan_saysWhenItCannotReadTheNewestRows() throws {
    try withLiveOpenCodeStore(checkpointed: openCodeTable, live: openCodeResetHardRow) { root in
        let copy = root.appendingPathComponent("copy", isDirectory: true)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: root.appendingPathComponent("opencode.db"), to: copy.appendingPathComponent("opencode.db"))
        let wal = copy.appendingPathComponent("opencode.db-wal")
        try FileManager.default.createDirectory(at: wal, withIntermediateDirectories: true)
        let report = try scanTree(copy)
        #expect(report.findings.isEmpty)
        #expect(report.warnings.map(\.code) == ["io.wal"])
        #expect(report.warnings.first?.message.contains("opencode.db-wal") == true)
    }
}
