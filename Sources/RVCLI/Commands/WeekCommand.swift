import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVPolicy

/// `rv week`: the Monday recap you opt into (v2 Reimagined, scene 12; v5c,
/// "Your week is a printout"). What your agents ran, where rv stepped in,
/// things lost, and the one habit worth a rule.
///
/// Read-only and local: it reads the decision log (or, without one, the
/// audit log) and never writes them, never talks to rvd, never reaches the
/// network. `--card` writes one SVG file of the same printout to the
/// current folder, and never overwrites a file.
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

    func run() throws {
        let ctx = CommandContext.current(command: Self.name, format: format)
        let home = try ctx.requireHome()
        let now = Date()
        let report = WeekReport(tally: WeekRun.tally(configDirectory: RVPolicyPaths.configDirectory(home: home), now: now))
        if ctx.explicitRobot {
            ctx.writeStdout(try RobotJSON.encode(report.robot, options: .compactISO8601) + "\n")
            return
        }
        var saved: String?
        if card {
            let file = URL(fileURLWithPath: CLIProcess.workspacePath(), isDirectory: true)
                .appendingPathComponent(report.cardFileName, isDirectory: false)
            do {
                try Data(report.card.utf8).write(to: file, options: .withoutOverwriting)
            } catch {
                try ctx.fail("rv \(Self.name): could not save \(report.cardFileName) here (is one there already?). Nothing written.\n")
            }
            saved = report.cardFileName
        }
        let palette = BoxInk.palette(isTerminal: CLIProcess.stdoutIsTTY(), environment: CLIProcess.environment())
        ctx.writeStdout(BoxInk.paint(report.text(saved: saved), palette: palette))
    }
}

/// Reads the week from what rvd already wrote.
enum WeekRun {
    static func tally(configDirectory: URL, now: Date, calendar: Calendar = .current) -> WeekTally {
        let decisions = decisionRows(configDirectory: configDirectory, now: now)
        let audit = decisions == nil
            ? AuditLedger(configDirectory: configDirectory).events(AuditFilter(
                since: WeekTally.window(now: now, calendar: calendar).start,
                kinds: [AuditEventKind.commandDenied.rawValue, AuditEventKind.commandObserved.rawValue]))
            : []
        return WeekTally(decisions: decisions, audit: audit, now: now, calendar: calendar)
    }

    /// The decision log's kept rows, or nil when this Mac keeps none:
    /// `decisions.enabled` is false, or this rvd never wrote one.
    static func decisionRows(configDirectory: URL, now: Date) -> [DecisionRecord]? {
        guard DecisionLog.isEnabled(inConfigDirectory: configDirectory) else { return nil }
        let log = DecisionLog(configDirectory: configDirectory)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: log.directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { return nil }
        // Every kept row, the oldest day file whole: a row from before the
        // window is what shows the log saw the whole week.
        return log.read(after: nil, now: now).records
    }
}

/// The printout, its JSON and its card, from one `WeekTally`.
///
///       ◆ your week with rv                       Nov 15 – 21
///
///          3,912   commands checked
///             11   times rv stepped in
///              0   things lost
///
///       busiest agent    Claude Code 71%
///       riskiest habit   core.git:push-force ×4  → rv rule
///       closest call     rm -rf ./build ../ Thu 02:14
///       quietest day     Sunday
///
///       → rv week --card   save it as an image
struct WeekReport: Equatable, Sendable {
    var tally: WeekTally
    var calendar: Calendar = .current

    /// Longest command the closest-call line shows before an ellipsis.
    static let callWidth = 40
    /// The header's width: the date range ends at this column.
    static let headerWidth = 55

    func text(saved: String? = nil) -> String {
        let glyph = CommandVocabulary.Glyph.self
        let title = "  \(glyph.rv.rawValue) your week with rv"
        let range = Self.range(tally.window, calendar: calendar)
        let gap = max(3, Self.headerWidth - title.count - range.count)
        var lines = [title + String(repeating: " ", count: gap) + range, ""]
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
        lines.append("")
        if let saved {
            lines.append("  \(glyph.done.rawValue) Saved \(DisplayedText.field(saved))")
        } else {
            lines.append("  \(glyph.next.rawValue) \(CommandVocabulary.Command.week.invocation) --card   save it as an image")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The lines under the counts that have honest data, in the frame's
    /// order.
    var detailLines: [String] {
        var lines: [String] = []
        if let busiest = tally.busiestAgent {
            lines.append(Self.detail("busiest agent", "\(Self.agentName(busiest.host)) \(busiest.percent)%"))
        }
        if let habit = tally.riskiestHabit {
            lines.append(Self.detail(
                "riskiest habit",
                "\(DisplayedText.field(habit.rule)) ×\(habit.count)  "
                    + "\(CommandVocabulary.Glyph.next.rawValue) \(CommandVocabulary.Command.rule.invocation)"))
        }
        if let call = tally.closestCall {
            lines.append(Self.detail(
                "closest call", "\(Self.clipped(DisplayedText.field(call.what))) \(Self.when(call.time, calendar: calendar))"))
        }
        if let quiet = tally.quietestDay {
            lines.append(Self.detail("quietest day", Self.weekdayName(quiet, calendar: calendar)))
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
            quietestDay: tally.quietestDay.map { Self.isoDay($0, calendar: calendar) }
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
        let inks: [Character: String] = ["◆": "#b8a9ff", "✓": "#6ee7b7", "→": "#7cc4ff", "✕": "#ff7a7a", "◐": "#ffcf6b"]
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

    /// `  busiest agent    Claude Code 71%`.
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
