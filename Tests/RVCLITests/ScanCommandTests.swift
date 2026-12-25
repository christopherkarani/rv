import Foundation
#if canImport(SQLite3)
import SQLite3
#endif
import Testing
import RVDomain
import RVPresentation
import RVScan
import RVTheme
@testable import RVCLI
import ArgumentParser

private func scanFixtureURL(_ relativePath: String) throws -> URL {
    let base = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("../RVScanTests/Fixtures", isDirectory: true)
        .standardizedFileURL
    let url = base.appendingPathComponent(relativePath)
    guard FileManager.default.fileExists(atPath: url.path) else {
        Issue.record("missing fixture \(relativePath) at \(url.path)")
        throw ScanFixtureError.missing(relativePath)
    }
    return url
}

private func withTempScanHome(_ body: (ScanHome, URL) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-cli-scan-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let home = try #require(ScanHome(validating: root.path))
    try body(home, root)
}

private func installClaudeFixture(into homeURL: URL) throws {
    let projects = homeURL
        .appendingPathComponent(".claude/projects/-tmp-rv-scan-fixture", isDirectory: true)
    try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
    let reset = try scanFixtureURL("claude/projects/-tmp-rv-scan-fixture/ac001-reset-hard.jsonl")
    try FileManager.default.copyItem(
        at: reset,
        to: projects.appendingPathComponent("ac001-reset-hard.jsonl")
    )
}

private func decodedJSON(_ text: String) throws -> [String: Any] {
    let object = try JSONSerialization.jsonObject(with: Data(text.utf8))
    return try #require(object as? [String: Any])
}

/// Runs the RVScan seam with the whole-history window the deleted
/// `ScanRun.Request.fixture` defaulted to.
private func scanReport(
    home: ScanHome,
    rootPath: String? = nil,
    hostFilter: ScanHostID? = nil,
    packIDs: [PackID] = dayOnePackIDs,
    includeGlobs: [String] = []
) throws -> ScanReport {
    try SessionScan().run(
        SessionScanRequest(
            home: home,
            now: Date(),
            rootPath: rootPath,
            includeGlobs: includeGlobs,
            hostFilter: hostFilter,
            timeWindow: .all,
            packIDs: packIDs
        )
    ).report
}

@Test func scanConfiguration_sessionsOnly_noRepoSubcommand() {
    #expect(ScanSessions.configuration.commandName == "sessions")
    #expect(Scan.configuration.defaultSubcommand == ScanSessions.self)
    let subcommandNames = Scan.configuration.subcommands.map { $0.configuration.commandName }
    #expect(subcommandNames == ["sessions"])
    #expect(subcommandNames.contains("repo") == false)
}

@Test func sessionScan_autoMode_findsClaudeDenyInTempHome() throws {
    try withTempScanHome { home, homeURL in
        try installClaudeFixture(into: homeURL)
        let report = try scanReport(home: home)
        #expect(report.findings.count == 1)
        #expect(report.findings.first?.ruleID.rawValue == "core.git:reset-hard")
        #expect(report.eventsExtracted == 1)
    }
}

// The Linux gate has no SQLite3 clang module (see scanLinkerSettings in
// Package.swift): this fixture-backed test compiles only where SQLite3 imports.
@Test func scanRobot_defaultRedaction_usesSchemaAndEllipsis() throws {
    try withTempScanHome { home, homeURL in
        try installClaudeFixture(into: homeURL)
        let report = try scanReport(home: home)
        let json = try renderScanSessionsRobot(from: report, showCommand: false)
        let object = try decodedJSON(json)
        #expect(object["schema"] as? String == "rv.scan.sessions.v1")
        #expect(RobotSchema.scanSessions == "rv.scan.sessions.v1")
        let findings = try #require(object["findings"] as? [[String: Any]])
        let row = try #require(findings.first)
        #expect(row["command_redacted"] as? String == "git …")
        #expect(row["command"] == nil || row["command"] is NSNull)
        #expect(row["rule_id"] as? String == "core.git:reset-hard")
        #expect((object["command"] as? String) == nil)
    }
}

@Test func scanRobot_showCommand_includesFullMatchingView() throws {
    try withTempScanHome { home, homeURL in
        try installClaudeFixture(into: homeURL)
        let report = try scanReport(home: home)
        let json = try renderScanSessionsRobot(from: report, showCommand: true)
        let object = try decodedJSON(json)
        let findings = try #require(object["findings"] as? [[String: Any]])
        let row = try #require(findings.first)
        #expect(row["command"] as? String == "git reset --hard")
        #expect(row["command_redacted"] as? String == "git …")
    }
}

@Test func scanRobot_pathEscapesLineAndBidiScalars() throws {
    try withTempScanHome { home, homeURL in
        let marker = "p\u{1B}[2J\u{2028}\u{2029}\u{202E}ok"
        let projects = homeURL.appendingPathComponent(".claude/projects/\(marker)", isDirectory: true)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let reset = try scanFixtureURL("claude/projects/-tmp-rv-scan-fixture/ac001-reset-hard.jsonl")
        let destination = projects.appendingPathComponent("ac001-reset-hard.jsonl")
        try FileManager.default.copyItem(at: reset, to: destination)
        let report = try scanReport(home: home)
        let json = try renderScanSessionsRobot(from: report, showCommand: false)
        #expect(json.unicodeScalars.contains { $0.value == 0x1B } == false)
        #expect(json.unicodeScalars.contains { $0.value == 0x2028 } == false)
        #expect(json.unicodeScalars.contains { $0.value == 0x2029 } == false)
        #expect(json.unicodeScalars.contains { $0.value == 0x202E } == false)
        #expect(json.contains("\\u001b"))
        #expect(json.contains("\\u2028"))
        #expect(json.contains("\\u2029"))
        #expect(json.contains("\\u202e"))
        let object = try decodedJSON(json)
        let findings = try #require(object["findings"] as? [[String: Any]])
        #expect(findings.first?["path"] as? String == destination.path)
    }
}

@Test func scanPretty_defaultRedaction_hidesFullArgv() throws {
    try withTempScanHome { home, homeURL in
        try installClaudeFixture(into: homeURL)
        let report = try scanReport(home: home)
        let outcome = try ScanRun.render(
            report: report,
            showCommand: false,
            appearance: .pretty(colorOffPalette),
            probe: ThemeProbe(
                terminal: TTYPair(stdinIsTTY: false, stdoutIsTTY: false),
                forbid: OutputForbid(
                    json: false,
                    robot: false,
                    plain: true,
                    ci: false,
                    noColor: .init(flag: false, env: false, termDumb: false)
                )
            )
        )
        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("git …"))
        #expect(outcome.stdout.contains("git reset --hard") == false)
        #expect(outcome.stdout.contains("core.git:reset-hard"))
    }
}

@Test func scanPrettyAndRobot_shareFindingCountAfterDedupe() throws {
    try withTempScanHome { home, homeURL in
        try installClaudeFixture(into: homeURL)
        let reset = try scanFixtureURL("claude/projects/-tmp-rv-scan-fixture/ac001-reset-hard.jsonl")
        let projects = homeURL
            .appendingPathComponent(".claude/projects/-tmp-rv-scan-fixture", isDirectory: true)
        try FileManager.default.copyItem(
            at: reset,
            to: projects.appendingPathComponent("dup-reset-hard.jsonl")
        )

        let report = try scanReport(home: home)

        let pretty = try ScanRun.render(
            report: report,
            showCommand: false,
            appearance: .pretty(colorOffPalette),
            probe: ThemeProbe(
                terminal: TTYPair(stdinIsTTY: false, stdoutIsTTY: false),
                forbid: OutputForbid(
                    json: false,
                    robot: false,
                    plain: true,
                    ci: false,
                    noColor: .init(flag: false, env: false, termDumb: false)
                )
            )
        )
        let robot = try renderScanSessionsRobot(from: report, showCommand: false)
        let object = try decodedJSON(robot)
        let findings = try #require(object["findings"] as? [[String: Any]])
        #expect(findings.count == 1)
        #expect(findings.first?["count"] as? Int == 2)
        #expect(pretty.stdout.contains("×2"))
    }
}

private enum ScanFixtureError: Error {
    case missing(String)
}
