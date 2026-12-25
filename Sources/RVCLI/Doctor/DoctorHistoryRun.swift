import ArgumentParser
import Foundation
import RVDomain
import RVPolicy
import RVPresentation
import RVService
import RVTheme
import RVTUI

/// `rv doctor history`: the last 7 days of what broke, what it cost and
/// who fixed it, from `doctor-history.jsonl`, the hook miss notes (costs)
/// and, when present, rvd's own health log (its stalls and restarts).
struct DoctorHistoryCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "history",
        abstract: "What broke in the last 7 days, what it cost, and who fixed it."
    )

    func run() async throws {
        let ctx = CommandContext.current(command: "doctor history", json: false, robot: false, plain: false, noColor: false)
        guard let home = ctx.home else { try ctx.failHomeMissing() }
        let config = DoctorHistoryRun.configDirectory(home: home)
        let now = Int64(Date().timeIntervalSince1970)
        let stories = DoctorHistoryRun.stories(configDirectory: config, home: home.rawValue, now: now)
        DoctorHistoryLog.markSeen(configDirectory: config, now: now)
        let lines = DoctorHistoryRun.renderer().render(stories, palette: ctx.appearance.palette)
        ctx.writeStdout(PrettyWriter.join(lines))
    }
}

enum DoctorHistoryRun {
    static func configDirectory(home: HomeDirectory) -> URL {
        URL(fileURLWithPath: OwnedPaths(home: home).configDirectory, isDirectory: true)
    }

    /// `RVDHealthLog`'s file, where rvd notes its own starts, stalls,
    /// hangs and restarts.
    static func healthLog(home: String) -> URL {
        URL(fileURLWithPath: RVDHealthLog.live(home: home).path, isDirectory: false)
    }

    /// The whole health log, the rotated file first: it holds about a week.
    static func healthText(home: String) -> String {
        let log = healthLog(home: home)
        return [URL(fileURLWithPath: log.path + ".1", isDirectory: false), log]
            .compactMap { DoctorHistoryLog.ownedRead($0, limit: 2 * RVDHealthLog.maxBytes) }
            .map { String(decoding: $0, as: UTF8.self) }
            .joined(separator: "\n")
    }

    /// Every story of the last week: rv's history, rvd's health log, and
    /// the hook stops rvd caused for costs (a command `rv observe on` let
    /// run unchecked was no stop).
    static func stories(configDirectory: URL, home: String, now: Int64) -> [DoctorHistoryStory] {
        let events = DoctorHistoryLog.read(url: DoctorHistoryLog.url(configDirectory: configDirectory), now: now)
        let health = DoctorHealthLog.events(healthText(home: home), now: now)
        let stops = HookMissNotes.read(url: HookMissNotes.url(configDirectory: configDirectory), now: now)
            .filter { $0.kind != .untrusted && $0.reason != HookMissNote.observeRan }.map(\.at)
        return DoctorHistoryStories.stories(events + health, stops: stops)
    }

    /// Local day and time words.
    static func renderer(timeZone: TimeZone = .current) -> DoctorHistoryRenderer {
        DoctorHistoryRenderer(
            day: { format($0, "EEE d MMM", timeZone: timeZone) },
            time: { format($0, "HH:mm", timeZone: timeZone) })
    }

    static func format(_ seconds: Int64, _ pattern: String, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))
    }

    /// The `Since you last looked:` block for bare `rv`, and marks it seen.
    /// Empty when nothing happened since.
    static func sinceBlock(home: HomeDirectory, now: Int64, palette: Palette) -> [String] {
        let config = configDirectory(home: home)
        let lastSeen = DoctorHistoryLog.lastSeen(configDirectory: config)
        let stories = stories(configDirectory: config, home: home.rawValue, now: now)
        DoctorHistoryLog.markSeen(configDirectory: config, now: now)
        return renderer().since(DoctorHistoryStories.since(stories, lastSeen: lastSeen), palette: palette)
    }

    /// The week's line for doctor's glance; nil when nothing broke.
    static func week(home: HomeDirectory, now: Int64) -> DoctorWeekSummary? {
        DoctorHistoryStories.week(stories(configDirectory: configDirectory(home: home), home: home.rawValue, now: now))
    }

    /// Appends `events`, best effort.
    static func record(_ events: [DoctorHistoryEvent], home: HomeDirectory, now: Int64) {
        guard events.isEmpty == false else { return }
        DoctorHistoryLog.append(events, configDirectory: configDirectory(home: home), now: now)
    }
}

/// rvd's own health log, read tolerantly: another change writes it, and its
/// shape may differ or be absent. Only a stall and what ended it (rvd
/// starting again, or answering calls again) become a story; everything
/// else is skipped.
enum DoctorHealthLog {
    static let check = "rvd-stall"
    /// rvd back this soon after a stall came back on its own (it restarts
    /// itself after a hang); later than that, someone started it.
    static let restartWindow: Int64 = 10 * 60
    /// The lines that show rvd running again after a hang.
    static let backWords: Set<String> = ["start", "serving"]

    struct Line: Equatable {
        var at: Int64
        var stall: Bool
        var seconds: Int?
        /// A minute of answered calls: rvd got over a stall without a restart.
        var answered = false
    }

    /// One line, when it names a time and a stall, a restart, a start or
    /// answered calls.
    static func line(_ text: Substring) -> Line? {
        guard text.utf8.count <= 4096,
              let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        else { return nil }
        let word = ["event", "kind", "type"].lazy.compactMap { object[$0] as? String }.first?.lowercased() ?? ""
        let stall = word.contains("stall") || word.contains("hang")
        let answered = word == "calls"
        guard stall || answered || backWords.contains(word) || word.contains("restart") else { return nil }
        var at: Int64?
        for key in ["at", "ts", "time", "timestamp"] {
            if let number = object[key] as? NSNumber {
                at = number.int64Value > 10_000_000_000 ? number.int64Value / 1000 : number.int64Value
            } else if let text = object[key] as? String {
                let parser = ISO8601DateFormatter()
                parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let date = parser.date(from: text) ?? ISO8601DateFormatter().date(from: text)
                at = date.map { Int64($0.timeIntervalSince1970) }
            }
            if at != nil { break }
        }
        guard let at, at >= 0 else { return nil }
        let seconds = (object["seconds"] as? NSNumber)?.intValue ?? (object["ms"] as? NSNumber).map { $0.intValue / 1000 }
        return Line(
            at: at, stall: stall, seconds: seconds.flatMap { $0 >= 0 && $0 < 1_000_000 ? $0 : nil }, answered: answered)
    }

    /// The lines worth reading: nearly all of the log is a `calls` line a
    /// minute, and only the first after a stall says anything here.
    static func lines(_ text: String) -> [Line] {
        var sawStall = false
        return text.split(separator: "\n").compactMap { raw in
            if raw.contains("\"calls\"") {
                guard sawStall else { return nil }
                sawStall = false
            }
            let parsed = line(raw)
            if parsed?.stall == true { sawStall = true }
            return parsed
        }
    }

    /// Stalls of the last week, each closed by what ended it.
    static func events(_ text: String, now: Int64) -> [DoctorHistoryEvent] {
        let lines = lines(text)
            .filter { $0.at >= now - DoctorHistoryLog.keepSeconds && $0.at <= now + 60 }.sorted { $0.at < $1.at }
        var events: [DoctorHistoryEvent] = []
        var openStall: Int64?
        for entry in lines {
            if entry.stall {
                guard openStall == nil else { continue }
                openStall = entry.at
                let words = "rvd stopped answering" + (entry.seconds.map { " · for \($0)s" } ?? "")
                events.append(DoctorHistoryEvent(at: entry.at, kind: .broke, check: check, words: words))
            } else if let stalled = openStall {
                let onItsOwn = entry.answered || entry.at - stalled <= restartWindow
                events.append(DoctorHistoryEvent(
                    at: entry.at, kind: onItsOwn ? .healed : .fixedByYou, check: check,
                    words: entry.answered ? "rvd answered again" : "Restarted rvd"))
                openStall = nil
            }
        }
        return events
    }
}
