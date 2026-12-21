import Foundation
import RVDomain
import RVPresentation
import RVTheme

/// `rv log` as the day board, `rv log <run>` as that run's receipt, and
/// `rv log other` as the calls that came with no agent run, in the bold
/// one look (`◆ rv` header, bars on what matters, text charts). Colour off
/// (a pipe, an agent, `NO_COLOR`) the same words print with no pill,
/// bars, charts or escapes.
public struct LogBoardRenderer {
    /// Cells in a run's activity strip on the board; on its receipt.
    static let stripCells = 8
    static let receiptStripCells = 24
    /// Events a receipt lists before `… N more`.
    static let receiptEvents = 6

    /// Makes a logged command safe to print: the CLI passes rv's redactor,
    /// so only the handful of commands a screen shows are redacted again
    /// on read, not every row of the week.
    let shown: @Sendable (String) -> String

    public init(shown: @escaping @Sendable (String) -> String = { $0 }) {
        self.shown = shown
    }

    // MARK: - The board

    public func board(_ board: LogBoard, ink: Ink, width: Int, seconds: Double? = nil, all: Bool = false) -> [String] {
        let width = max(60, min(width, 110))
        var lines: [String] = []
        let right = "last \(board.windowDays) days · this Mac" + (ink.timingIfWorthIt(seconds).map { "  " + $0 } ?? "")
        lines.append(ink.header("log", pill: board.observing ? .observing : nil, right: right, width: width))
        lines.append("")
        guard board.runs.isEmpty == false || board.other.isEmpty == false else {
            lines.append("  " + "No agent commands in the last \(board.windowDays) days.")
            if board.rvChecks > 0 {
                lines.append("  " + ink.detail("· Hidden: rv's own checks ×" + Self.count(board.rvChecks)))
            }
            lines.append("")
            lines.append(ink.hint("Check rv is guarding:", command: CommandVocabulary.program + " doctor"))
            return lines
        }

        // Today, and the week.
        var today: [String] = [ink.name(Self.count(board.todayCommands)) + ink.detail(board.todayCommands == 1 ? " command" : " commands")]
        if board.todayStopped > 0 { today.append(ink.bad("\(board.todayStopped) stopped")) }
        if board.todayCopied > 0 { today.append(ink.command("\(board.todayCopied) kept a copy")) }
        if board.todayWouldStop > 0 { today.append(ink.warn("\(board.todayWouldStop) would stop")) }
        if board.todayStopped == 0, board.todayCopied == 0, board.todayWouldStop == 0 {
            today.append(ink.detail(board.todayCommands == 0 ? "quiet so far" : "nothing to say"))
        }
        lines.append("  " + Self.label("Today", ink) + today.joined(separator: ink.detail("  ·  ")))
        var week: [String] = []
        let spark = ink.spark(board.week)
        var stops: [String] = []
        if board.weekStopped > 0 { stops.append(ink.bad("\(board.weekStopped) stopped")) }
        if board.weekWouldStop > 0 { stops.append(ink.warn("\(board.weekWouldStop) would stop")) }
        if stops.isEmpty { stops.append(ink.detail("nothing stopped")) }
        week.append((spark.isEmpty ? "" : spark + "  ") + stops.joined(separator: ink.detail("  ·  ")))
        if let busiest = board.busiestDay { week.append(ink.detail("most on " + busiest)) }
        if board.weekCopied > 0 {
            week.append(ink.command("\(board.weekCopied) \(board.weekCopied == 1 ? "copy" : "copies")") + ink.detail(" you can take back"))
        }
        lines.append("  " + Self.label("This week", ink) + week.joined(separator: ink.detail("  ·  ")))
        lines.append("")

        // One line per run, under day headings.
        let shown = all ? board.runs : Array(board.runs.prefix(LogBoard.shownRuns))
        let agentWidth = max(6, shown.map(\.agent.count).max() ?? 6)
        // Everything but the folder is a fixed width; the folder takes
        // what is left so the widest row fits `width`.
        let countsWidth = shown.map { Ink.visibleWidth(Self.counts(stopped: $0.stopped, copied: $0.copied, wouldStop: $0.wouldStop, ink: ink)) }.max() ?? 1
        let stripWidth = ink.colorsEnabled ? Self.stripCells + 3 : 0
        let fixed = 2 + 4 + 7 + (agentWidth + 2) + 2 + 7 + 8 + stripWidth + countsWidth
        let folderWidth = max(6, min(22, shown.compactMap { $0.folderName?.count }.max() ?? 8, width - fixed))
        var heading: String?
        for run in shown {
            let day = LogBoard.dayHeading(run.last, now: board.now, calendar: board.calendar)
            if day != heading {
                lines.append("  " + ink.detail(day))
                heading = day
            }
            lines.append(runLine(run, board: board, ink: ink, folderWidth: folderWidth, agentWidth: agentWidth))
        }
        if shown.count < board.runs.count {
            let more = board.runs.count - shown.count
            lines.append(Self.spread("  " + ink.detail("… \(more) more \(more == 1 ? "run" : "runs")"),
                                     ink.command(CommandVocabulary.program + " log --all"), width: width))
        }

        // The newest stop, on a red bar.
        if let (stop, number) = board.newestStop {
            lines.append("")
            let context = (number.map { ink.link("#\($0)", url: "") + " " } ?? "") + stop.agent + " · " + LogBoard.ago(stop.time, now: board.now)
            let what = Self.cut(DisplayedText.field(stop.command.map(self.shown) ?? "a command"), to: width - 10 - Ink.visibleWidth(context))
            lines.append(Self.spread("  " + ink.bar(.bad, ink.mark(.stopped) + " " + ink.name(what)), ink.detail(context), width: width))
            lines.append("  " + ink.bar(.bad, "  " + ink.detail(Self.sentence(RuleWords.words(rule: stop.rule ?? "")))))
        }

        // What is left out.
        var hidden: [String] = []
        if board.rvChecks > 0 { hidden.append("rv's own checks ×" + Self.count(board.rvChecks)) }
        if board.other.isEmpty == false { hidden.append("\(Self.count(board.other.count)) \(board.other.count == 1 ? "call" : "calls") with no agent run") }
        if hidden.isEmpty == false {
            lines.append("")
            let left = "  " + ink.detail("· Hidden: " + hidden.joined(separator: " · "))
            if board.other.isEmpty {
                lines.append(left)
            } else {
                lines += Self.fit(left, ink.command(CommandVocabulary.program + " log other"), width: width)
            }
        }
        lines.append("")
        if let first = board.runs.first {
            lines.append(ink.hint("Open a run:", command: CommandVocabulary.program + " log \(first.number)"))
        }
        return lines
    }

    private func runLine(_ run: LogBoardRun, board: LogBoard, ink: Ink, folderWidth: Int, agentWidth: Int) -> String {
        let number = ink.command(Self.pad("#\(run.number)", 4))
        let time = ink.detail(Self.pad(LogViewModel.timeLabel(run.last, calendar: board.calendar), 7))
        let agent = Self.pad(DisplayedText.field(run.agent), agentWidth + 2)
        let folder = Self.pad(Self.cut(DisplayedText.field(run.folderName ?? "–"), to: folderWidth), folderWidth + 2)
        let length = ink.detail(Self.pad(run.lengthLabel, 7))
        let commands = ink.detail(Self.pad(Self.count(run.commands), 6, right: true)) + "  "
        let strip = Self.strip(run.strip(cells: Self.stripCells, all: board.callsByRun[run.session] ?? []), ink: ink)
        let counts = Self.counts(stopped: run.stopped, copied: run.copied, wouldStop: run.wouldStop, ink: ink)
        return "  " + number + time + agent + folder + length + commands + (strip.isEmpty ? "" : strip + "   ") + counts
    }

    // MARK: - One run

    public func receipt(_ run: LogBoardRun, board: LogBoard, ink: Ink, width: Int) -> [String] {
        let width = max(60, min(width, 110))
        var lines: [String] = []
        let span = LogBoard.span(run.first, run.last, now: board.now, calendar: board.calendar)
        let title = "#\(run.number) " + DisplayedText.field(run.agent)
        // The folder gives way first: cut from the left, its name kept.
        let room = width - 4 - 2 - title.count - 2 - span.count - 2
        let note = run.folder.map { Self.cutLeft(DisplayedText.field($0), to: room) }
        lines.append(ink.header(title, note: note, right: span, width: width))
        lines.append("")

        var ran = Self.count(run.commands) + (run.commands == 1 ? " command" : " commands")
        if run.topPrograms.isEmpty == false {
            ran += ink.detail("  ·  " + run.topPrograms.map { "\($0.name) ×\($0.count)" }.joined(separator: "  ·  "))
        }
        lines.append("  " + Self.label("Ran", ink) + ran)
        let strip = Self.strip(run.strip(cells: Self.receiptStripCells, all: board.callsByRun[run.session] ?? []), ink: ink)
        if strip.isEmpty == false { lines.append("  " + Self.label("Activity", ink) + strip) }
        lines.append("  " + Self.label("Stopped", ink) + (run.stopped == 0 ? ink.detail("nothing")
            : ink.bad("\(run.stopped)") + ink.detail("  ·  these did not run")))
        if run.copied > 0 { lines.append("  " + Self.label("Copies", ink) + ink.command("\(run.copied)") + ink.detail("  ·  rv undo takes them back")) }
        if run.wouldStop > 0 { lines.append("  " + Self.label("Would stop", ink) + ink.warn("\(run.wouldStop)") + ink.detail("  ·  observe mode let them run")) }

        if run.events.isEmpty == false {
            lines.append("")
            // Stops first, then copies, then would-stops; newest first in each.
            let ordered = run.events.filter { $0.kind == .stopped } + run.events.filter { $0.kind == .copied }
                + run.events.filter { $0.kind == .wouldStop }
            for event in ordered.prefix(Self.receiptEvents) {
                lines += eventCard(event, board: board, ink: ink, width: width)
            }
            if ordered.count > Self.receiptEvents {
                lines.append(Self.spread("  " + ink.detail("… \(ordered.count - Self.receiptEvents) more"),
                                         ink.command(CommandVocabulary.program + " log \(run.number) --all"), width: width))
            }
        }
        lines.append("")
        if run.copied > 0 {
            lines.append(ink.hint("Take back a copy:", command: CommandVocabulary.program + " undo"))
        } else {
            lines.append(ink.hint("Every row:", command: CommandVocabulary.program + " log \(run.number) --all"))
        }
        return lines
    }

    private func eventCard(_ event: LogActivity, board: LogBoard, ink: Ink, width: Int) -> [String] {
        let tone: Tone
        let mark: String
        let note: String
        switch event.kind {
        case .stopped:
            tone = .bad
            mark = ink.mark(.stopped)
            note = "stopped"
        case .copied:
            tone = .command
            mark = ink.command(Mark.kept.rawValue)
            note = "copy kept"
        case .wouldStop:
            tone = .warn
            mark = ink.mark(.watching)
            note = "would stop · ran"
        case .ran:
            tone = .detail
            mark = ink.mark(.done)
            note = "ran"
        }
        let when = LogBoard.when(event.time, now: board.now, calendar: board.calendar)
        let what = Self.cut(DisplayedText.field(event.command.map(self.shown) ?? "a command"), to: width - 14 - when.count - note.count)
        return [
            Self.spread("  " + ink.bar(tone, mark + " " + ink.name(what)), ink.detail(when + " · " + note), width: width),
            "  " + ink.bar(tone, "  " + ink.detail(Self.sentence(RuleWords.words(rule: event.rule ?? "")))),
        ]
    }

    // MARK: - Calls with no run

    public func other(_ board: LogBoard, ink: Ink, width: Int) -> [String] {
        let width = max(60, min(width, 110))
        let count = board.other.count
        var lines = [ink.header("log other", note: "\(count) \(count == 1 ? "call" : "calls") with no agent run",
                                right: "last \(board.windowDays) days", width: width)]
        lines.append("")
        guard count > 0 else {
            lines.append("  Every call came from an agent run.")
            return lines
        }
        lines.append("  " + ink.detail("These came straight into rv's hooks without an agent session:"))
        lines.append("  " + ink.detail("usually a script or a test, not an agent you started."))
        var heading: String?
        for burst in board.otherBursts {
            let day = LogBoard.dayHeading(burst.last, now: board.now, calendar: board.calendar)
            if day != heading {
                lines.append("")
                lines.append("  " + ink.detail(day))
                heading = day
            }
            let first = LogViewModel.timeLabel(burst.first, calendar: board.calendar)
            let last = LogViewModel.timeLabel(burst.last, calendar: board.calendar)
            let when = first == last ? first : first + "–" + last
            let agents = burst.agents.map { DisplayedText.field($0) }.joined(separator: ", ")
            lines.append("  " + ink.detail(Self.pad(when, 13)) + Self.pad(agents, 24) + Self.pad("\(burst.count)", 5, right: true) + "  "
                + ink.detail(Self.cut(burst.commands.prefix(3).map { DisplayedText.field(self.shown($0)) }.joined(separator: ", "), to: width - 48)))
            if let folder = burst.folders.first {
                lines.append("  " + String(repeating: " ", count: 13) + ink.detail("in " + Self.cut(DisplayedText.field(folder), to: width - 20)))
            }
        }
        lines.append("")
        lines.append(ink.hint("Every row, with rule names:", command: CommandVocabulary.program + " log --json"))
        return lines
    }

    // MARK: - Pieces

    /// `✕ 1  ↶ 3  ◐ 4`, or `✓` when rv had nothing to say.
    static func counts(stopped: Int, copied: Int, wouldStop: Int, ink: Ink) -> String {
        var parts: [String] = []
        if stopped > 0 { parts.append(ink.mark(.stopped) + " " + ink.bad("\(stopped)")) }
        if copied > 0 { parts.append(ink.command(Mark.kept.rawValue + " \(copied)")) }
        if wouldStop > 0 { parts.append(ink.mark(.watching) + " " + ink.warn("\(wouldStop)")) }
        return parts.isEmpty ? ink.mark(.done) : parts.joined(separator: "  ")
    }

    /// The strip in colour; empty with colour off (the counts carry it).
    static func strip(_ cells: [LogStripCell], ink: Ink) -> String {
        guard ink.colorsEnabled else { return "" }
        let blocks = Array("▁▂▃▄▅▆▇")
        return cells.map { cell -> String in
            switch cell {
            case .empty: " "
            case .level(let level): ink.detail(String(blocks[max(0, min(6, level - 1))]))
            case .stopped: ink.bad("▇")
            case .wouldStop: ink.warn("▇")
            case .copied: ink.command("▇")
            }
        }.joined()
    }

    static func label(_ text: String, _ ink: Ink) -> String {
        text + String(repeating: " ", count: max(1, 12 - text.count))
    }

    static func count(_ n: Int) -> String {
        let digits = String(n)
        guard digits.count > 3 else { return digits }
        var out = ""
        for (index, char) in digits.reversed().enumerated() {
            if index > 0, index % 3 == 0 { out.append(",") }
            out.append(char)
        }
        return String(out.reversed())
    }

    static func pad(_ text: String, _ width: Int, right: Bool = false) -> String {
        let room = max(0, width - text.count)
        return right ? String(repeating: " ", count: room) + text : text + String(repeating: " ", count: room)
    }

    static func cut(_ text: String, to width: Int) -> String {
        let width = max(4, width)
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count <= width ? flat : String(flat.prefix(width - 1)) + "…"
    }

    /// `changing rv itself` → `Changing rv itself.`
    static func sentence(_ words: String) -> String {
        guard let first = words.first else { return "" }
        return first.uppercased() + words.dropFirst() + "."
    }

    /// `…ts/.rv-wave1/combined-1218`: the end of a path kept.
    static func cutLeft(_ text: String, to width: Int) -> String {
        let width = max(4, width)
        return text.count <= width ? text : "…" + String(text.suffix(width - 1))
    }

    /// `spread` when both fit on one line; else `left`, and `right` on its
    /// own line pushed to the edge.
    static func fit(_ left: String, _ right: String, width: Int) -> [String] {
        if Ink.visibleWidth(left) + 2 + Ink.visibleWidth(right) <= width { return [spread(left, right, width: width)] }
        return [left, String(repeating: " ", count: max(2, width - Ink.visibleWidth(right))) + right]
    }

    /// `left` and `right` on one line of `width`, right pushed to the edge.
    static func spread(_ left: String, _ right: String, width: Int) -> String {
        let gap = max(2, width - Ink.visibleWidth(left) - Ink.visibleWidth(right))
        return left + String(repeating: " ", count: gap) + right
    }
}
