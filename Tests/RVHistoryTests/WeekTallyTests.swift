import Foundation
import RVDomain
@testable import RVHistory
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Saturday 2026-11-28 15:00 UTC. The week is Sun 22 to Sat 28.
private let now = Date(timeIntervalSince1970: 1_795_878_000)

private let utc: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}()

private func time(_ text: String) -> Date {
    try! Date(text, strategy: Date.ISO8601FormatStyle())
}

/// The fixture decision log (`Fixtures/week/decisions`), copied owner-only
/// into a fresh config folder and read as `rv week` reads it.
private func fixtureRows() throws -> [DecisionRecord] {
    try fixtureLog().rows(since: now.addingTimeInterval(-DecisionLog.maxAge), now: now).records
}

private func fixtureLog() throws -> DecisionLog {
    let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/week/decisions", isDirectory: true)
    let config = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-week-\(UUID().uuidString)", isDirectory: true)
    let log = DecisionLog(configDirectory: config)
    try FileManager.default.createDirectory(at: log.directory, withIntermediateDirectories: true)
    chmod(config.path, 0o700)
    chmod(log.directory.path, 0o700)
    for name in try FileManager.default.contentsOfDirectory(atPath: source.path) {
        let target = log.directory.appendingPathComponent(name)
        try FileManager.default.copyItem(at: source.appendingPathComponent(name), to: target)
        chmod(target.path, 0o600)
    }
    return log
}

private func row(
    _ verdict: DecisionVerdict, _ at: String, host: HookHost = .claude, command: String = "ls",
    rule: String? = nil, wouldBe: String? = nil
) -> DecisionRecord {
    DecisionRecord(
        time: time(at), verdict: verdict, host: .hook(host), tool: .bash, command: command, rule: rule,
        wouldBe: wouldBe.map { DecisionWouldBe(verdict: .denied, rule: $0) })
}

@Suite("WeekTally")
struct WeekTallyTests {
    @Test("the fixture week: every line from the decision log")
    func fixtureWeek() throws {
        let tally = WeekTally(decisions: try fixtureRows(), audit: [], now: now, calendar: utc)
        #expect(tally.window.start == time("2026-11-22T00:00:00Z"))
        #expect(tally.window.end == now)
        #expect(tally.commandsChecked == 32)
        // rv's own files, rm -rf ./build ../, and an eval rv could not read.
        #expect(tally.stopped == 3)
        // push --force ×3, reset --hard, clean -fdx; the five judge notes are not counted.
        #expect(tally.wouldStop == 5)
        #expect(tally.steppedIn == 8)
        // rv keeps no record of a loss, so the line is never claimed.
        #expect(tally.thingsLost == nil)
        #expect(tally.busiestAgent == .init(host: "claude", commands: 23, percent: 71))
        #expect(tally.riskiestHabit == .init(
            rule: "core.git:push-force", count: 3, stopped: 0, wouldStop: 3, last: time("2026-11-26T03:00:00Z")))
        #expect(tally.closestCall == .init(
            time: time("2026-11-26T02:14:00Z"), host: "claude", rule: "core.filesystem:rm-rf-parent",
            what: "rm -rf ./build ../"))
        #expect(tally.quietestDay == time("2026-11-22T00:00:00Z"))
        #expect(tally.coversWeek)
        #expect(tally.wouldStopByPack == ["core.git": 5])
    }

    @Test("an empty log: zero counts, and no line it cannot back")
    func emptyLog() {
        let tally = WeekTally(decisions: [], audit: [], now: now, calendar: utc)
        #expect(tally.commandsChecked == 0)
        #expect(tally.steppedIn == 0)
        #expect(tally.thingsLost == nil)
        #expect(tally.busiestAgent == nil)
        #expect(tally.riskiestHabit == nil)
        #expect(tally.closestCall == nil)
        #expect(tally.quietestDay == nil)
    }

    @Test("a log that began this week has no quietest day: the days before it were not seen")
    func partialWeek() {
        let rows = [row(.allowed, "2026-11-25T10:00:00Z"), row(.allowed, "2026-11-26T10:00:00Z")]
        let tally = WeekTally(decisions: rows, audit: [], now: now, calendar: utc)
        #expect(tally.commandsChecked == 2)
        #expect(tally.coversWeek == false)
        #expect(tally.quietestDay == nil)
    }

    @Test("today is not over, so it is never the quietest day; ties go to the earlier day")
    func quietestSkipsToday() {
        var rows = [row(.allowed, "2026-11-20T10:00:00Z")]
        for day in 22...27 { rows.append(row(.allowed, "2026-11-\(day)T10:00:00Z")) }
        let tally = WeekTally(decisions: rows, audit: [], now: now, calendar: utc)
        #expect(tally.quietestDay == time("2026-11-22T00:00:00Z"))
    }

    @Test("rows outside the window are not counted")
    func window() {
        let rows = [
            row(.denied, "2026-11-21T23:59:59Z", rule: "core.git:push-force"),
            row(.denied, "2026-11-28T15:00:01Z", rule: "core.git:push-force"),
            row(.allowed, "2026-11-22T00:00:00Z"),
        ]
        let tally = WeekTally(decisions: rows, audit: [], now: now, calendar: utc)
        #expect(tally.commandsChecked == 1)
        #expect(tally.stopped == 0)
    }

    @Test("one stop is not a habit; judge, rv's own files and unreadable commands never are")
    func habitNeedsRepeats() {
        let rows = [
            row(.denied, "2026-11-23T10:00:00Z", rule: "core.git:reset-hard"),
            row(.allowed, "2026-11-23T11:00:00Z", wouldBe: "core.judge:laya-block"),
            row(.allowed, "2026-11-23T12:00:00Z", wouldBe: "core.judge:laya-block"),
            row(.denied, "2026-11-23T13:00:00Z", rule: "rv.self:home-rv-config"),
            row(.denied, "2026-11-23T14:00:00Z", rule: "rv.self:home-rv-config"),
            row(.refused, "2026-11-23T15:00:00Z", rule: "observe.floor:unanalyzable"),
            row(.refused, "2026-11-23T16:00:00Z", rule: "observe.floor:unanalyzable"),
        ]
        let tally = WeekTally(decisions: rows, audit: [], now: now, calendar: utc)
        #expect(tally.riskiestHabit == nil)
        #expect(tally.stopped == 5)
        #expect(tally.wouldStop == 0)
    }

    @Test("habit ties go to the most recent rule")
    func habitTie() {
        let rows = [
            row(.denied, "2026-11-23T10:00:00Z", rule: "core.git:reset-hard"),
            row(.denied, "2026-11-23T11:00:00Z", rule: "core.git:reset-hard"),
            row(.allowed, "2026-11-24T10:00:00Z", wouldBe: "core.git:push-force"),
            row(.allowed, "2026-11-24T11:00:00Z", wouldBe: "core.git:push-force"),
        ]
        let habit = WeekTally(decisions: rows, audit: [], now: now, calendar: utc).riskiestHabit
        #expect(habit?.rule == "core.git:push-force")
        #expect(habit?.wouldStop == 2)
    }

    @Test("the closest call is the newest real stop, never a would-stop, the judge or rv's own files")
    func closestCall() {
        let rows = [
            row(.denied, "2026-11-23T10:00:00Z", command: "git reset --hard", rule: "core.git:reset-hard"),
            row(.denied, "2026-11-24T10:00:00Z", command: "rm -rf ~/x", rule: "core.filesystem:rm-rf-root-home"),
            row(.allowed, "2026-11-25T10:00:00Z", command: "git push -f", wouldBe: "core.git:push-force"),
            row(.denied, "2026-11-26T10:00:00Z", command: "cat ~/.config/rv/x", rule: "rv.self:home-rv-config"),
            row(.refused, "2026-11-27T10:00:00Z", command: "eval $X", rule: "rv.indeterminate:dynamic"),
        ]
        let call = WeekTally(decisions: rows, audit: [], now: now, calendar: utc).closestCall
        #expect(call?.what == "rm -rf ~/x")
        #expect(call?.time == time("2026-11-24T10:00:00Z"))
    }

    @Test("a file tool's stop shows the tool and the path")
    func closestCallFile() {
        let record = DecisionRecord(
            time: time("2026-11-24T10:00:00Z"), verdict: .denied, host: .hook(.codex), tool: .file(.read),
            path: "~/.ssh/id_ed25519", rule: "core.secrets:ssh-key")
        let call = WeekTally(decisions: [record], audit: [], now: now, calendar: utc).closestCall
        #expect(call?.what == "Read ~/.ssh/id_ed25519")
        #expect(call?.host == "codex")
    }

    @Test("the terminal counts as a command checked, never as the busiest agent")
    func busiestSkipsTerminal() {
        let rows = (0..<3).map { _ in
            DecisionRecord(time: time("2026-11-24T10:00:00Z"), verdict: .allowed, host: .tty, tool: .bash, command: "ls")
        } + [row(.allowed, "2026-11-24T11:00:00Z", host: .codex)]
        let tally = WeekTally(decisions: rows, audit: [], now: now, calendar: utc)
        #expect(tally.commandsChecked == 4)
        #expect(tally.busiestAgent == .init(host: "codex", commands: 1, percent: 25))
    }

    @Test("without a decision log, the audit log gives the stops and nothing that needs every command")
    func auditOnly() {
        func event(_ kind: AuditEventKind, _ rule: String, _ at: String) -> AuditEvent {
            AuditEvent(time: time(at), kind: kind, decision: kind == .commandDenied ? .denied : .allowed,
                       subject: rule, agent: "claude", source: "audit.jsonl")
        }
        let audit = [
            event(.commandDenied, "core.git:push-force", "2026-11-23T10:00:00Z"),
            event(.commandObserved, "core.git:push-force", "2026-11-24T10:00:00Z"),
            event(.commandObserved, "core.judge:laya-block", "2026-11-24T11:00:00Z"),
            event(.commandObserved, "core.git:push-force", "2026-11-20T10:00:00Z"),
            event(.secretUse, "OPENAI", "2026-11-24T12:00:00Z"),
        ]
        let tally = WeekTally(decisions: nil, audit: audit, now: now, calendar: utc)
        #expect(tally.commandsChecked == nil)
        #expect(tally.thingsLost == nil)
        #expect(tally.stopped == 1)
        #expect(tally.wouldStop == 1)
        #expect(tally.riskiestHabit?.rule == "core.git:push-force")
        #expect(tally.riskiestHabit?.count == 2)
        #expect(tally.busiestAgent == nil)
        #expect(tally.closestCall == nil)
        #expect(tally.quietestDay == nil)
    }

    @Test("the audit log is ignored when the decision log is there")
    func decisionLogWins() {
        let audit = [AuditEvent(time: time("2026-11-23T10:00:00Z"), kind: .commandDenied, decision: .denied,
                                subject: "core.git:push-force", source: "audit.jsonl")]
        let tally = WeekTally(decisions: [], audit: audit, now: now, calendar: utc)
        #expect(tally.stopped == 0)
    }

    @Test("the window is seven local days in the calendar's time zone")
    func localWindow() {
        var nairobi = Calendar(identifier: .gregorian)
        nairobi.timeZone = TimeZone(secondsFromGMT: 3 * 3600)!
        let window = WeekTally.window(now: now, calendar: nairobi)
        #expect(window.start == time("2026-11-21T21:00:00Z"))
        #expect(now.timeIntervalSince(window.start) <= DecisionLog.maxAge)
    }
}

@Suite("WeekTally, review fixes")
struct WeekTallyReviewTests {
    @Test("a day file rv cannot read is named, and the quietest day is left out")
    func skippedDay() throws {
        let log = try fixtureLog()
        // Group-readable: the owner-only reader refuses it.
        chmod(log.fileURL(day: "2026-11-24").path, 0o644)
        let rows = log.rows(since: now.addingTimeInterval(-DecisionLog.maxAge), now: now)
        #expect(rows.skippedDays == ["2026-11-24"])
        let tally = WeekTally(decisions: rows.records, audit: [], skippedDays: rows.skippedDays, now: now, calendar: utc)
        #expect(tally.commandsChecked == 22)
        #expect(tally.skippedDays == ["2026-11-24"])
        #expect(tally.coversWeek)
        #expect(tally.quietestDay == nil)
    }

    @Test("every fixture day reads: nothing skipped")
    func nothingSkipped() throws {
        let rows = try fixtureLog().rows(since: now.addingTimeInterval(-DecisionLog.maxAge), now: now)
        #expect(rows.skippedDays.isEmpty)
        #expect(rows.records.count == 33)
    }

    @Test("the closest call is redacted again on read")
    func redactedOnRead() {
        let raw = DecisionRecord(
            time: time("2026-11-24T10:00:00Z"), verdict: .denied, host: .hook(.claude), tool: .bash,
            command: "GITHUB_TOKEN=ghp_abcdefghijklmnopqrstuvwxyz0123456789 rm -rf /Users/ann/app",
            rule: "core.filesystem:rm-rf-parent")
        let call = WeekTally(
            decisions: [raw], audit: [], home: HomePath(validating: "/Users/ann"), now: now, calendar: utc
        ).closestCall
        #expect(call?.what.contains("ghp_") == false)
        #expect(call?.what.hasSuffix("rm -rf ~/app") == true)
        let file = DecisionRecord(
            time: time("2026-11-24T11:00:00Z"), verdict: .denied, host: .hook(.codex), tool: .file(.read),
            path: "/Users/ann/.ssh/id_ed25519", rule: "core.secrets:ssh-key")
        let fileCall = WeekTally(
            decisions: [file], audit: [], home: HomePath(validating: "/Users/ann"), now: now, calendar: utc
        ).closestCall
        #expect(fileCall?.what == "Read ~/.ssh/id_ed25519")
    }

    @Test("a would-be allow is no would-stop, as in rv log")
    func wouldBeAllow() {
        let record = DecisionRecord(
            time: time("2026-11-24T10:00:00Z"), verdict: .allowed, host: .hook(.claude), tool: .bash, command: "ls",
            wouldBe: DecisionWouldBe(verdict: .allowed, rule: "core.git:push-force"))
        let tally = WeekTally(decisions: [record], audit: [], now: now, calendar: utc)
        #expect(tally.wouldStop == 0)
        #expect(tally.wouldStopByPack.isEmpty)
    }

    @Test("the terminal's own stops count, but are never the habit or the closest call")
    func terminalStops() {
        let rows = (0..<3).map { hour in
            DecisionRecord(time: time("2026-11-24T1\(hour):00:00Z"), verdict: .denied, host: .tty, tool: .bash,
                           command: "git push --force", rule: "core.git:push-force")
        }
        let tally = WeekTally(decisions: rows, audit: [], now: now, calendar: utc)
        #expect(tally.stopped == 3)
        #expect(tally.riskiestHabit == nil)
        #expect(tally.closestCall == nil)
        let watched = (0..<2).map { hour in
            DecisionRecord(time: time("2026-11-24T1\(hour):00:00Z"), verdict: .allowed, host: .tty, tool: .bash,
                           command: "git push --force",
                           wouldBe: DecisionWouldBe(verdict: .denied, rule: "core.git:push-force"))
        }
        let ttyWould = WeekTally(decisions: watched, audit: [], now: now, calendar: utc)
        #expect(ttyWould.wouldStop == 2)
        #expect(ttyWould.riskiestHabit == nil)
        let audit = (0..<2).map { hour in
            AuditEvent(time: time("2026-11-24T1\(hour):00:00Z"), kind: .commandDenied, decision: .denied,
                       subject: "core.git:push-force", agent: nil, source: "audit.jsonl")
        }
        let fromAudit = WeekTally(decisions: nil, audit: audit, now: now, calendar: utc)
        #expect(fromAudit.stopped == 2)
        #expect(fromAudit.riskiestHabit == nil)
    }
}

@Suite("Week recap setting")
struct WeekRecapSettingTests {
    private func config(_ json: String?) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-recap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let json {
            try Data(json.utf8).write(to: directory.appendingPathComponent("config.json"))
        }
        return directory
    }

    @Test("off unless week.recap is exactly true")
    func optIn() throws {
        #expect(WeekRecapSetting.isOn(inConfigDirectory: try config(nil)) == false)
        #expect(WeekRecapSetting.isOn(inConfigDirectory: try config("{}")) == false)
        #expect(WeekRecapSetting.isOn(inConfigDirectory: try config(#"{"week":{"recap":"yes"}}"#)) == false)
        #expect(WeekRecapSetting.isOn(inConfigDirectory: try config(#"{"week":{"recap":false}}"#)) == false)
        #expect(WeekRecapSetting.isOn(inConfigDirectory: try config("not json")) == false)
        #expect(WeekRecapSetting.isOn(inConfigDirectory: try config(#"{"week":{"recap":true}}"#)))
    }
}
