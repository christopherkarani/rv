#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVTheme

/// `rv week`: the Monday recap you opt into (v2 Reimagined, scene 12; v5c,
/// "Your week is a printout"). What your agents ran, where rv stepped in,
/// and the one habit worth a rule.
///
/// Read-only and local: it reads the decision log (or, without one, the
/// audit log) and never writes them, never talks to rvd, never reaches the
/// network. `--card` writes one owner-only SVG file of the same printout
/// to the current folder: never over a file, never inside rv's config.
struct WeekCommand: AsyncParsableCommand {
    static let name = CommandVocabulary.Command.week.rawValue

    static let configuration = CommandConfiguration(
        commandName: name,
        abstract: "Your week with rv: commands checked, where rv stepped in, one habit worth a rule."
    )

    @Flag(name: .customLong("card"), help: "Also save the recap as an image (an SVG file in this folder).")
    var card = false

    @OptionGroup
    var format: FormatFlags

    func validate() throws {
        if card, format.json || format.robot {
            throw ValidationError("--card saves the printout; it does not go with --json.")
        }
    }

    func run() throws {
        let ctx = CommandContext.current(command: Self.name, format: format)
        let home = try ctx.requireHome()
        let now = Date()
        let configDirectory = RVPolicyPaths.configDirectory(home: home)
        let report = WeekReport(tally: WeekRun.tally(configDirectory: configDirectory, home: home, now: now))
        if ctx.explicitRobot {
            ctx.writeStdout(try RobotJSON.encode(report.robot, options: .compactISO8601) + "\n")
            return
        }
        var saved: String?
        if card {
            let folder = URL(fileURLWithPath: CLIProcess.workspacePath(), isDirectory: true)
            if WeekCard.isInside(folder, configDirectory) {
                try ctx.failError("not inside rv's own folder; run it from another folder", detail: ["Nothing written"])
            }
            guard WeekCard.write(report.card, to: folder.appendingPathComponent(report.cardFileName, isDirectory: false)) else {
                try ctx.failError("could not save \(report.cardFileName) here (is one there already?)", detail: ["Nothing written"])
            }
            saved = report.cardFileName
        }
        let palette = BoxInk.palette(isTerminal: CLIProcess.stdoutIsTTY(), environment: CLIProcess.environment())
        let width = terminalColumns(isTerminal: CLIProcess.stdoutIsTTY())
        ctx.writeStdout(report.text(saved: saved, ink: Ink(palette), width: width))
        // What agents spent, by day (`rv budget`); nothing when rv counted nothing.
        let spend = BudgetRun.weekText(BudgetRun.read(.live(home: home)), ink: Ink(palette), width: width)
        if spend.isEmpty == false { ctx.writeStdout("\n" + spend) }
    }
}

/// The card file: owner-only, never over a file, never through a link,
/// never inside rv's config folder.
enum WeekCard {
    /// Whether `folder` is `configDirectory` or under it, links resolved.
    static func isInside(_ folder: URL, _ configDirectory: URL) -> Bool {
        let inner = folder.resolvingSymlinksInPath().standardizedFileURL.path
        let outer = configDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        return inner == outer || inner.hasPrefix(outer.hasSuffix("/") ? outer : outer + "/")
    }

    /// Creates `file` 0600 with `O_EXCL | O_NOFOLLOW` and writes `text`;
    /// false when it exists or anything fails (a partial file is removed).
    static func write(_ text: String, to file: URL) -> Bool {
        let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        var bytes = Array(text.utf8)[...]
        var ok = true
        while bytes.isEmpty == false {
            let written = bytes.withUnsafeBytes { Foundation.write(fd, $0.baseAddress, $0.count) }
            if written < 0, errno == EINTR { continue }
            guard written > 0 else { ok = false; break }
            bytes = bytes.dropFirst(written)
        }
        if close(fd) != 0 { ok = false }
        if ok == false { unlink(file.path) }
        return ok
    }
}

/// Reads the week from what rvd already wrote.
enum WeekRun {
    static func tally(configDirectory: URL, home: HomePath?, now: Date, calendar: Calendar = .current) -> WeekTally {
        let rows = decisionRows(configDirectory: configDirectory, now: now)
        let audit = rows == nil
            ? AuditLedger(configDirectory: configDirectory).events(AuditFilter(
                since: WeekTally.window(now: now, calendar: calendar).start,
                kinds: [AuditEventKind.commandDenied.rawValue, AuditEventKind.commandObserved.rawValue]))
            : []
        return WeekTally(
            decisions: rows?.records, audit: audit, skippedDays: rows?.skippedDays ?? [], home: home,
            now: now, calendar: calendar)
    }

    /// The decision log's kept rows, or nil when this Mac keeps none:
    /// `decisions.enabled` is false, or this rvd never wrote one.
    static func decisionRows(configDirectory: URL, now: Date) -> DecisionLogRows? {
        guard DecisionLog.isEnabled(inConfigDirectory: configDirectory) else { return nil }
        let log = DecisionLog(configDirectory: configDirectory)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: log.directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { return nil }
        // Every kept row, the oldest day file whole: a row from before the
        // window is what shows the log saw the whole week. Days that could
        // not be read are named, never dropped silently.
        return log.rows(since: now.addingTimeInterval(-DecisionLog.maxAge), now: now)
    }
}

/// The printout, its JSON and its card, from one `WeekTally`.
///
///        rv   week                                   Nov 15 – 21
///
///          3,912   commands checked
///             11   times rv stepped in
///
///       Busiest agent    Claude Code 71%
///       Riskiest habit   core.git:push-force ×4 · see rv rule
///       Closest call     rm -rf ./build ../ Thu 02:14
///       Quietest day     Sunday
///
///       > Save it as an image: rv log week --card
struct WeekReport: Equatable, Sendable {
    var tally: WeekTally
    var calendar: Calendar = .current

    /// Longest command the closest-call line shows before an ellipsis.
    static let callWidth = 40
    /// The header's width: the date range ends at this column.
    static let headerWidth = 55

    func text(saved: String? = nil, ink: Ink = Ink(colorOffPalette), width: Int = WeekReport.headerWidth) -> String {
        let range = Self.range(tally.window, calendar: calendar)
        var lines = [ink.header(CommandVocabulary.Command.week.rawValue, right: range, width: min(width, Self.headerWidth)), ""]
        if let checked = tally.commandsChecked {
            lines.append(Self.count(checked, checked == 1 ? "command checked" : "commands checked"))
        }
        lines.append(Self.count(tally.steppedIn, tally.steppedIn == 1 ? "time rv stepped in" : "times rv stepped in"))
        if let lost = tally.thingsLost {
            lines.append(Self.count(lost, lost == 1 ? "thing lost" : "things lost"))
        }
        let details = detailLines
        if details.isEmpty == false {
            lines.append("")
            lines += details
        }
        if let skipped = skippedNote {
            lines += ["", skipped]
        }
        lines.append("")
        if let saved {
            lines.append(ink.doneLine("Saved \(DisplayedText.field(saved))"))
        } else {
            lines.append(ink.hint("Save it as an image:", command: "\(CommandVocabulary.Alias.logWeek.invocation) --card"))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// `  Skipped 1 decision-log day rv could not read (2026-11-24): counts may be short.`
    var skippedNote: String? {
        let days = tally.skippedDays
        guard days.isEmpty == false else { return nil }
        return "  Skipped \(days.count) decision-log \(days.count == 1 ? "day" : "days") rv could not read "
            + "(\(days.map(DisplayedText.field).joined(separator: ", "))): counts may be short."
    }

    /// The lines under the counts that have honest data, in the frame's
    /// order.
    var detailLines: [String] {
        var lines: [String] = []
        if let busiest = tally.busiestAgent {
            lines.append(Self.detail("Busiest agent", "\(Self.agentName(busiest.host)) \(busiest.percent)%"))
        }
        if let habit = tally.riskiestHabit {
            lines.append(Self.detail(
                "Riskiest habit",
                "\(DisplayedText.field(habit.rule)) ×\(habit.count) · see \(CommandVocabulary.Command.rule.invocation)"))
        }
        if let call = tally.closestCall {
            lines.append(Self.detail(
                "Closest call", "\(Self.clipped(DisplayedText.field(call.what))) \(Self.when(call.time, calendar: calendar))"))
        }
        if let quiet = tally.quietestDay {
            lines.append(Self.detail("Quietest day", Self.weekdayName(quiet, calendar: calendar)))
        }
        return lines
    }

    // MARK: - JSON

    var robot: Robot {
        Robot(
            windowStart: tally.window.start, windowEnd: tally.window.end,
            commandsChecked: tally.commandsChecked, steppedIn: tally.steppedIn, stopped: tally.stopped,
            wouldStop: tally.wouldStop, thingsLost: tally.thingsLost,
            busiestAgent: tally.busiestAgent.map {
                Robot.Agent(host: $0.host, commands: $0.commands, percent: $0.percent)
            },
            riskiestHabit: tally.riskiestHabit.map {
                Robot.Habit(rule: $0.rule, count: $0.count, stopped: $0.stopped, wouldStop: $0.wouldStop, last: $0.last)
            },
            closestCall: tally.closestCall.map { Robot.Call(time: $0.time, host: $0.host, rule: $0.rule, what: $0.what) },
            quietestDay: tally.quietestDay.map { Self.isoDay($0, calendar: calendar) },
            skippedDays: tally.skippedDays
        )
    }

    /// `rv.week.v1`. A field rv cannot count is `null`, never a guess.
    struct Robot: Encodable, Equatable {
        let schema = "rv.week.v1"
        var windowStart: Date
        var windowEnd: Date
        var commandsChecked: Int?
        var steppedIn: Int
        var stopped: Int
        var wouldStop: Int
        var thingsLost: Int?
        var busiestAgent: Agent?
        var riskiestHabit: Habit?
        var closestCall: Call?
        /// Local `yyyy-MM-dd`.
        var quietestDay: String?
        /// Decision-log days that could not be read: the counts may be short.
        var skippedDays: [String]

        struct Agent: Encodable, Equatable {
            var host: String
            var commands: Int
            var percent: Int
        }

        struct Habit: Encodable, Equatable {
            var rule: String
            var count: Int
            var stopped: Int
            var wouldStop: Int
            var last: Date

            enum CodingKeys: String, CodingKey {
                case rule, count, stopped, last
                case wouldStop = "would_stop"
            }
        }

        struct Call: Encodable, Equatable {
            var time: Date
            var host: String
            var rule: String
            var what: String
        }

        enum CodingKeys: String, CodingKey {
            case schema, stopped
            case windowStart = "window_start"
            case windowEnd = "window_end"
            case commandsChecked = "commands_checked"
            case steppedIn = "stepped_in"
            case wouldStop = "would_stop"
            case thingsLost = "things_lost"
            case busiestAgent = "busiest_agent"
            case riskiestHabit = "riskiest_habit"
            case closestCall = "closest_call"
            case quietestDay = "quietest_day"
            case skippedDays = "skipped_days"
        }

        /// Every key always present, `null` when not counted.
        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(schema, forKey: .schema)
            try container.encode(windowStart, forKey: .windowStart)
            try container.encode(windowEnd, forKey: .windowEnd)
            try container.encode(commandsChecked, forKey: .commandsChecked)
            try container.encode(steppedIn, forKey: .steppedIn)
            try container.encode(stopped, forKey: .stopped)
            try container.encode(wouldStop, forKey: .wouldStop)
            try container.encode(thingsLost, forKey: .thingsLost)
            try container.encode(busiestAgent, forKey: .busiestAgent)
            try container.encode(riskiestHabit, forKey: .riskiestHabit)
            try container.encode(closestCall, forKey: .closestCall)
            try container.encode(quietestDay, forKey: .quietestDay)
            try container.encode(skippedDays, forKey: .skippedDays)
        }
    }

    // MARK: - Card

    /// `rv-week-2026-11-28.svg`, named for the week's last day.
    var cardFileName: String {
        "rv-week-\(Self.isoDay(tally.window.end, calendar: calendar)).svg"
    }

    /// The printout as an SVG: the same lines in a monospace font on a
    /// dark card, the leading glyphs in their colours.
    var card: String {
        let lines = text().split(separator: "\n", omittingEmptySubsequences: false).dropLast()
            .filter { $0.contains("--card") == false }
        let lineHeight = 22, charWidth = 9, pad = 24
        let width = pad * 2 + charWidth * max(Self.headerWidth, lines.map(\.count).max() ?? 0)
        let height = pad * 2 + lineHeight * lines.count
        var svg = [
            ##"<svg xmlns="http://www.w3.org/2000/svg" width="\##(width)" height="\##(height)" viewBox="0 0 \##(width) \##(height)">"##,
            ##"<rect width="100%" height="100%" rx="12" fill="#0c0c0f"/>"##,
            ##"<g font-family="ui-monospace, SFMono-Regular, Menlo, monospace" font-size="15" fill="#ececf1" xml:space="preserve">"##,
        ]
        for (index, line) in lines.enumerated() where line.isEmpty == false {
            let y = pad + lineHeight * index + 16
            svg.append(##"<text x="\##(pad)" y="\##(y)">\##(Self.svgLine(String(line)))</text>"##)
        }
        svg += ["</g>", "</svg>"]
        return svg.joined(separator: "\n") + "\n"
    }

    /// One line, XML-escaped, with its glyphs in their colours.
    static func svgLine(_ line: String) -> String {
        let inks: [Character: String] = ["◆": "#b8a9ff", "✓": "#6ee7b7", "✕": "#ff7a7a", "◐": "#ffcf6b"]
        var out = ""
        for character in line {
            switch character {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            default:
                if let ink = inks[character] {
                    out += ##"<tspan fill="\##(ink)">\##(character)</tspan>"##
                } else {
                    out.append(character)
                }
            }
        }
        return out
    }

    // MARK: - Words

    /// `     3,912   commands checked`.
    static func count(_ value: Int, _ label: String) -> String {
        let number = NewsReport.number(value)
        return "  " + String(repeating: " ", count: max(0, 8 - number.count)) + number + "   " + label
    }

    /// `  Busiest agent    Claude Code 71%`.
    static func detail(_ label: String, _ value: String) -> String {
        "  " + label + String(repeating: " ", count: max(1, 17 - label.count)) + value
    }

    static func clipped(_ text: String) -> String {
        text.count > callWidth ? String(text.prefix(callWidth - 1)) + "…" : text
    }

    /// The name a person knows an agent by; the raw host otherwise.
    static func agentName(_ host: String) -> String {
        switch HookHost(rawValue: host) {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .cursor: "Cursor"
        case .opencode: "OpenCode"
        case .openclaw: "OpenClaw"
        case .grok: "Grok"
        case .pi: "Pi"
        case .hermes: "Hermes"
        case .antigravity: "Antigravity"
        case .muse: "Muse"
        case nil: DisplayedText.field(host)
        }
    }

    static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
    static let weekdays = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]

    /// `Nov 15 – 21`, or `Nov 29 – Dec 5` across a month, in English on
    /// every locale.
    static func range(_ window: DateInterval, calendar: Calendar) -> String {
        let start = calendar.dateComponents([.month, .day], from: window.start)
        let end = calendar.dateComponents([.month, .day], from: window.end)
        let startMonth = months[((start.month ?? 1) - 1 + 12) % 12]
        let endMonth = months[((end.month ?? 1) - 1 + 12) % 12]
        let tail = start.month == end.month ? "\(end.day ?? 1)" : "\(endMonth) \(end.day ?? 1)"
        return "\(startMonth) \(start.day ?? 1) – \(tail)"
    }

    /// `Thu 02:14`, local time.
    static func when(_ time: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.weekday, .hour, .minute], from: time)
        let day = weekdays[((parts.weekday ?? 1) - 1 + 7) % 7].prefix(3)
        return "\(day) " + String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    static func weekdayName(_ day: Date, calendar: Calendar) -> String {
        weekdays[((calendar.component(.weekday, from: day)) - 1 + 7) % 7]
    }

    static func isoDay(_ time: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: time)
        return String(format: "%04d-%02d-%02d", parts.year ?? 1970, parts.month ?? 1, parts.day ?? 1)
    }
}
