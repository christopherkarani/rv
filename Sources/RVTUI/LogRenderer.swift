import RVDomain
import RVPresentation
import RVTheme

/// `rv log` at a terminal width.
public struct LogFrame: Equatable, Sendable {
    public var model: LogViewModel
    /// Terminal columns, or nil for no limit: piped output keeps every
    /// cell whole, so `rv log | grep` sees full commands.
    public var columns: Int?
    /// How long reading the logs took, shown grey as `[24ms]`; nil shows
    /// no time.
    public var seconds: Double?

    public init(model: LogViewModel, columns: Int? = 80, seconds: Double? = nil) {
        self.model = model
        self.columns = columns
        self.seconds = seconds
    }
}

/// Paints `rv log` in rv ink (`RVTheme.Ink`).
///
/// `rv log`: a grey `>` headline (`3 runs on this Mac, last 7 days`) with
/// the time the read took, a runs table (run, agent, age, stopped: the
/// stopped count red, would-stops amber `◐ n`, none a grey `–`), then any
/// rows with no run in fixed columns, one grey summary line, and hints
/// whose commands are blue. `rv log <run>`: a `◆ rv log <run> · <agent>`
/// heading, then that run's rows.
///
/// Rows are fixed columns (time, agent, verdict, rule, command, code), a
/// day line above rows from an earlier day. Columns are as wide as their
/// widest cell, in terminal columns (`TerminalWidth`). When a row is too
/// wide the command is cut first (to `minimumCommand`), then the rule (to
/// `minimumRule`), then the code column goes, then the command is cut
/// again; a cut cell ends in `…`. Lines of prose wrap. Without color
/// (piped, `NO_COLOR`, `TERM=dumb`) every ink is the identity: the same
/// words with no escapes.
public struct LogRenderer: FrameRenderer {
    public init() {}

    static let indent = "  "
    static let gap = "  "
    /// Between the runs table's columns.
    static let runGap = "   "
    /// The command keeps this much while anything else can give.
    static let minimumCommand = 18
    /// The rule keeps this much: enough for a pack and the start of a name
    /// (`core.git:re…`).
    static let minimumRule = 12

    public func render(_ frame: LogFrame, palette: Palette) -> [String] {
        let ink = Ink(palette)
        let model = frame.model
        let proseWidth = frame.columns.map { max(1, $0 - Self.indent.count) }
        let timing = frame.seconds.map { " " + ink.detail(Ink.timing($0)) } ?? ""
        var lines: [String] = []
        if case .one(_, let shortID, let agent)? = model.runMatch {
            let words = "log " + DisplayedText.field(shortID) + " · " + DisplayedText.field(agent)
            lines.append(ink.rv(words) + timing)
            lines.append("")
            if let empty = model.emptyMessage {
                lines += Self.wrapped(empty, width: proseWidth).map { Self.indent + $0 }
            } else {
                lines += rows(model.rows, columns: frame.columns, palette: palette)
            }
        } else if model.runs.isEmpty, model.looseRows.isEmpty {
            let empty = model.emptyMessage ?? model.runsHeadline + "."
            lines.append(ink.hintMark + " " + empty + timing)
        } else {
            lines.append(ink.hintMark + " " + model.runsHeadline + timing)
            if model.runs.isEmpty == false {
                lines.append("")
                lines += runsTable(model.runs, columns: frame.columns, ink: ink)
            }
            if model.looseRows.isEmpty == false {
                lines.append("")
                if model.runs.isEmpty == false { lines.append(Self.indent + ink.detail("with no run")) }
                lines += rows(model.looseRows, columns: frame.columns, palette: palette)
            }
        }
        if model.ledgerOff == false, model.rows.isEmpty == false || model.judgeNotesHidden > 0 {
            lines.append("")
            lines += Self.summaryLines(model.summaryParts, width: proseWidth).map { Self.indent + ink.detail($0) }
        }
        if let skipped = model.skippedNote {
            lines += Self.wrapped(skipped, width: proseWidth).map { Self.indent + ink.detail($0) }
        }
        let hints = hints(model, ink: ink)
        if hints.isEmpty == false {
            lines.append("")
            lines += hints
        }
        return lines
    }

    /// `> One run in full: rv log cc8a1  · your week: rv log week`, then
    /// `> Every row, judge notes too: rv log --all` when rows are hidden.
    private func hints(_ model: LogViewModel, ink: Ink) -> [String] {
        let log = CommandVocabulary.program + " log"
        var lines: [String] = []
        if model.runMatch == nil, model.rows.isEmpty == false || model.judgeNotesHidden > 0 {
            let week = "your week: " + ink.command(log + " week")
            if let first = model.runs.first {
                lines.append(ink.hint("One run in full:", command: log + " " + LogViewModel.runWord(first.shortID))
                    + "  · " + week)
            } else {
                lines.append(ink.hintMark + " Your week: " + ink.command(log + " week"))
            }
        }
        if let next = model.next {
            let why = next.why.prefix(1).uppercased() + next.why.dropFirst()
            lines.append(ink.hint(why + ":", command: next.command))
        }
        if case .one? = model.runMatch {
            lines.append(ink.hint("Every run:", command: log))
        }
        return lines
    }

    /// The runs table: a grey header, then one line per run.
    private func runsTable(_ runs: [LogRunSummary], columns: Int?, ink: Ink) -> [String] {
        let header = ["run", "agent", "age"]
        let cells = runs.map { [DisplayedText.field($0.shortID), DisplayedText.field($0.agent), $0.age] }
        var widths = header.map(TerminalWidth.of)
        for row in cells {
            for (index, cell) in row.enumerated() { widths[index] = max(widths[index], TerminalWidth.of(cell)) }
        }
        func lead(_ row: [String]) -> String {
            zip(row, widths).map { TerminalWidth.pad($0, to: $1) }.joined(separator: Self.runGap)
        }
        var lines = [Self.indent + ink.detail(lead(header) + Self.runGap + "stopped")]
        for (run, row) in zip(runs, cells) {
            var plain: [String] = []
            var painted: [String] = []
            if run.stopped > 0 {
                plain.append("\(run.stopped)")
                painted.append(ink.bad("\(run.stopped)"))
            }
            if run.wouldStop > 0 {
                plain.append("◐ \(run.wouldStop)")
                painted.append(ink.warn("◐ \(run.wouldStop)"))
            }
            let start = Self.indent + lead(row) + Self.runGap
            var line = start + (painted.isEmpty ? ink.detail("–") : painted.joined(separator: " "))
            let used = TerminalWidth.of(start) + (plain.isEmpty ? 1 : TerminalWidth.of(plain.joined(separator: " ")))
            if let text = run.firstSave {
                // The star in the heading ink, the words plain, cut to fit.
                let star = LogFirstSave.star
                let room = columns.map { $0 - used - Self.runGap.count } ?? Int.max
                if room > TerminalWidth.of(star) {
                    let shown = room == Int.max ? text : TerminalWidth.clip(text, to: room)
                    line += Self.runGap + (shown.hasPrefix(star)
                        ? paint(star, slot: ink.palette.heading, reset: ink.palette.reset) + shown.dropFirst(star.count)
                        : shown)
                }
            }
            lines.append(line)
        }
        return lines
    }

    /// Rows in fixed columns, a day line above rows from an earlier day.
    private func rows(_ rows: [LogRow], columns: Int?, palette: Palette) -> [String] {
        let widths = Self.widths(rows, columns: columns)
        var lines: [String] = []
        var day: String?
        for row in rows {
            if let label = row.dayLabel, label != day {
                day = label
                lines.append(Self.indent + label)
            }
            lines.append(self.row(for: row, widths: widths, palette: palette))
            if let star = firstSaveLine(row, widths: widths, columns: columns, palette: palette) {
                lines.append(star)
            }
        }
        return lines
    }

    private func row(for row: LogRow, widths: Widths, palette: Palette) -> String {
        // Only the verdict's glyph carries ink; its word and every other
        // cell stay plain.
        let glyph = row.verdict.glyph.rawValue
        let ink = row.verdict == .stopped ? palette.deny : palette.mark
        func cell(_ text: String, _ width: Int, padded: Bool = true) -> String {
            let shown = TerminalWidth.clip(text, to: width)
            return padded ? TerminalWidth.pad(shown, to: width) : shown
        }
        let verdict = cell(row.verdict.label, widths.verdict)
        var cells = [
            cell(row.timeLabel, widths.time),
            cell(DisplayedText.field(row.agent), widths.agent),
            verdict.hasPrefix(glyph)
                ? paint(glyph, slot: ink, reset: palette.reset) + verdict.dropFirst(glyph.count)
                : verdict,
            cell(DisplayedText.field(row.rule), widths.rule),
        ]
        let command = Self.command(row, to: widths.command)
        if widths.code > 0 {
            cells.append(cell(command, widths.command))
            cells.append(DisplayedText.field(row.code ?? ""))
        } else {
            cells.append(cell(command, widths.command, padded: false))
        }
        let line = Self.indent + cells.joined(separator: Self.gap)
        // A row with no code ends in its padding.
        return row.code == nil ? String(line.reversed().drop(while: { $0 == " " }).reversed()) : line
    }

    /// The first save's line, under its row's verdict cell (v3): the
    /// `★` in the heading ink, the words plain.
    private func firstSaveLine(_ row: LogRow, widths: Widths, columns: Int?, palette: Palette) -> String? {
        guard let text = row.firstSave else { return nil }
        let lead = Self.indent.count + widths.time + widths.agent + Self.gap.count * 2
        let room = columns.map { max(1, $0 - lead) }
        let shown = room.map { TerminalWidth.clip(text, to: $0) } ?? text
        let star = LogFirstSave.star
        let painted = shown.hasPrefix(star)
            ? paint(star, slot: palette.heading, reset: palette.reset) + shown.dropFirst(star.count)
            : shown
        return String(repeating: " ", count: lead) + painted
    }

    struct Widths: Equatable {
        var time: Int
        var agent: Int
        var verdict: Int
        var rule: Int
        var command: Int
        /// 0 when the code column was dropped for room.
        var code: Int

        /// The row width, indent included.
        var total: Int {
            let columns = code > 0 ? 6 : 5
            return LogRenderer.indent.count + time + agent + verdict + rule + command + code
                + LogRenderer.gap.count * (columns - 1)
        }
    }

    /// Column widths for `rows` in `columns` (nil: every cell whole).
    static func widths(_ rows: [LogRow], columns: Int?) -> Widths {
        func widest(_ cell: (LogRow) -> String) -> Int {
            rows.map { TerminalWidth.of(cell($0)) }.max() ?? 0
        }
        let rule = widest { DisplayedText.field($0.rule) }
        let command = widest { DisplayedText.field($0.command) }
        var widths = Widths(
            time: widest(\.timeLabel),
            agent: widest { DisplayedText.field($0.agent) },
            verdict: widest(\.verdict.label),
            rule: rule,
            command: command,
            code: widest { DisplayedText.field($0.code ?? "") }
        )
        guard let columns else { return widths }
        func over() -> Int { widths.total - columns }
        // 1. The command gives, down to its minimum.
        widths.command = max(min(command, minimumCommand), command - max(0, over()))
        // 2. Then the rule, down to its minimum.
        if over() > 0 { widths.rule = max(min(rule, minimumRule), rule - over()) }
        // 3. Then the code column goes.
        if over() > 0 { widths.code = 0 }
        // 4. Then the command again, keeping one column.
        if over() > 0 { widths.command = max(1, widths.command - over()) }
        return widths
    }

    /// The command cell in `width`: a shell command keeps its start
    /// (`git reset --hard orig…`); a file keeps the end of its path, where
    /// the name is (`Read …/id_ed25519`), and drops the tool too when the
    /// cell is narrow (`…d_ed25519`).
    static func command(_ row: LogRow, to width: Int) -> String {
        let command = DisplayedText.field(row.command)
        let tool = DisplayedText.field(row.tool)
        guard TerminalWidth.of(command) > width, width > 1, row.target.isEmpty == false,
              row.recordedCommand == nil, command.hasPrefix(tool + " ")
        else {
            return TerminalWidth.clip(command, to: width)
        }
        let path = String(command.dropFirst(tool.count + 1))
        let lead = width >= TerminalWidth.of(tool) + 2 + minimumPathTail ? tool + " …" : "…"
        return lead + TerminalWidth.suffix(path, fitting: width - TerminalWidth.of(lead))
    }

    /// Path characters a cut file cell keeps before it also drops the tool.
    static let minimumPathTail = 10

    /// The summary parts joined with ` · `, broken between parts (and
    /// inside one only when it alone is too wide) to fit `width`.
    static func summaryLines(_ parts: [String], width: Int?) -> [String] {
        guard let width else { return [parts.joined(separator: " · ")] }
        var lines: [String] = []
        var line = ""
        for part in parts {
            let candidate = line.isEmpty ? part : line + " · " + part
            if TerminalWidth.of(candidate) <= width {
                line = candidate
                continue
            }
            if line.isEmpty == false { lines.append(line) }
            let pieces = TerminalWidth.wrap(part, width: width)
            lines += pieces.dropLast()
            line = pieces.last ?? ""
        }
        if line.isEmpty == false { lines.append(line) }
        return lines
    }

    static func wrapped(_ text: String, width: Int?) -> [String] {
        guard let width else { return [text] }
        return TerminalWidth.wrap(text, width: width)
    }
}
