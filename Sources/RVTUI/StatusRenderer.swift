import RVDomain
import RVPresentation
import RVTheme

/// Bare `rv` on a terminal, in the one look (bolder, 2026-12-20): `◆ rv`
/// and the folder, rvd's pulse on the right; a few Title-case rows;
/// the newest stop on a red bar; the next command last. Colour off it
/// reads `◆ rv · ~/code/app · ● on · guarding 2 agents · 0.4.0`, the bar is two
/// spaces and the week's sparkline is gone, so a pipe keeps every fact.
public struct StatusRenderer: FrameRenderer {
    /// The widest the header and the card stretch, whatever the terminal.
    public static let maxWidth = 96

    public init() {}

    public func render(_ model: StatusViewModel, palette: Palette) -> [String] {
        render(model, palette: palette, width: 80)
    }

    public func render(_ model: StatusViewModel, palette: Palette, width: Int) -> [String] {
        let ink = Ink(palette)
        let width = min(max(width, 40), Self.maxWidth)
        var rows: [Screen.Row] = [Screen.Row("Today", today(model, ink: ink))]
        if let spent = model.spent {
            rows.append(Screen.Row("Spent", self.spent(spent, ink: ink)))
        }
        if model.eventsRecorded {
            rows.append(Screen.Row("This week", week(model, ink: ink)))
        }
        if model.agents.isEmpty == false {
            rows.append(Screen.Row("Agents", agents(model.agents, ink: ink)))
        }
        rows.append(Screen.Row("Keys", keys(model, ink: ink)))
        if let auto = model.auto {
            rows.append(Screen.Row("Auto", self.auto(auto, ink: ink)))
        }
        var blocks: [Screen.Block] = [header(model), .gap, .rows(rows)]
        if let last = model.last {
            blocks += [.gap, .raw(card(last, ink: ink, width: width))]
        }
        blocks += [.gap, next(model.next)]
        return Screen(blocks).render(ink, width: width)
            .split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
    }

    // MARK: - Header

    /// `◆ rv  ~/code/app            ● on · guarding 2 agents · 0.4.0`.
    /// A pill only when rv is not guarding as asked: OFF when rvd is down
    /// or rv is not set up, WATCHING when every agent is observed.
    private func header(_ model: StatusViewModel) -> Screen.Block {
        let (pill, state) = coverage(model)
        var right = state
        if model.observingAll, model.coverage == .serviceDown {
            right += " · \(CommandVocabulary.Glyph.watched.rawValue) observing, so commands run unchecked"
        }
        right += " · \(model.version)"
        // The ◆ says the same state as the words on the right.
        let mark: Verdict? = switch model.coverage {
        case .agents(_, 0): .on
        case .agents, .observing: .watching
        case .noAgents, .serviceDown, .notInstalled: nil
        }
        return .header("", pill: pill, state: mark, note: model.folder, right: right)
    }

    private func coverage(_ model: StatusViewModel) -> (Verdict?, String) {
        let guarding = CommandVocabulary.PlannedWord.guarding
        let watching = CommandVocabulary.PlannedWord.watching
        let watched = CommandVocabulary.Glyph.watched.rawValue
        switch model.coverage {
        case .agents(let g, 0):
            return (nil, "● on · \(guarding) \(agents(g))")
        case .agents(0, let w):
            return (nil, "\(watched) \(watching) \(agents(w))")
        case .agents(let g, let w):
            return (nil, "● \(guarding) \(agents(g)) · \(watched) \(watching) \(w)")
        case .observing:
            // The pill says watching and the Agents row names them.
            return (.watching, "nothing stops · end it: rv observe off")
        case .noAgents:
            return (nil, "● running, no agents connected")
        case .serviceDown:
            return (.off, "\(CommandVocabulary.Glyph.stopped.rawValue) rvd is not running")
        case .notInstalled:
            return (.off, "○ not set up")
        }
    }

    // MARK: - Rows

    private func today(_ model: StatusViewModel, ink: Ink) -> [Screen.Span] {
        guard model.eventsRecorded else {
            return [Screen.Span("not counted, rv keeps no log", .detail)]
        }
        var parts: [Screen.Span] = []
        if let checked = model.commandsChecked {
            parts.append(Screen.Span("\(grouped(checked)) checked"))
        }
        if model.wouldStopToday > 0 {
            parts.append(Screen.Span(
                "\(grouped(model.wouldStopToday)) \(CommandVocabulary.Glyph.watched.eventWord ?? "")", .warn))
        }
        let stopped = "\(grouped(model.stoppedToday)) \(CommandVocabulary.Glyph.stopped.eventWord ?? "")"
        parts.append(Screen.Span(stopped, model.stoppedToday > 0 ? .bad : .plain))
        return joined(parts)
    }

    /// `$12.40 of $20  ▇▇▇▇▇░░░  62%  ·  ≈ 3.1M tokens`, or `$12.40 today`
    /// with no budget. Amber past 80%, red at the line.
    private func spent(_ spent: StatusSpent, ink: Ink) -> [Screen.Span] {
        let tone: Tone = switch spent.line {
        case .spent: .bad
        case .warned: .warn
        case .none, .under: .plain
        }
        var spans = [Screen.Span(spent.money, tone)]
        if let limit = spent.limit {
            spans.append(Screen.Span(" of \(limit)"))
            let meter = ink.meter(Double(spent.percent ?? 0) / 100, width: 24)
            if meter.isEmpty == false { spans += [Screen.Span("  "), Screen.Span(meter)] }
            if let percent = spent.percent { spans.append(Screen.Span("  \(percent)%", .detail)) }
        } else {
            spans.append(Screen.Span(" today", .detail))
        }
        if let tokens = spent.tokens {
            spans += [Screen.Span("  "), Screen.Span("·", .detail), Screen.Span("  "), Screen.Span(tokens, .detail)]
        }
        return spans
    }

    /// `▁▂▁▃▅▂▇  31 stopped  ·  most on Thursday`; colour off the sparkline
    /// is gone and the numbers say it.
    private func week(_ model: StatusViewModel, ink: Ink) -> [Screen.Span] {
        let total = model.week.reduce(0, +)
        guard total > 0 else { return [Screen.Span("nothing stopped this week", .detail)] }
        var parts: [Screen.Span] = [
            Screen.Span("\(grouped(model.stoppedThisWeek)) \(CommandVocabulary.Glyph.stopped.eventWord ?? "")"),
        ]
        if model.wouldStopThisWeek > 0 {
            parts.append(Screen.Span(
                "\(grouped(model.wouldStopThisWeek)) \(CommandVocabulary.Glyph.watched.eventWord ?? "")"))
        }
        if let day = model.busiestDay {
            parts.append(Screen.Span("most on \(day)", .detail))
        }
        let spark = ink.spark(model.week)
        return (spark.isEmpty ? [] : [Screen.Span(spark), Screen.Span("  ")]) + joined(parts)
    }

    /// `claude ● guarding  ·  codex ◐ watching`.
    private func agents(_ agents: [StatusViewModel.Agent], ink: Ink) -> [Screen.Span] {
        // Up to three agents in a state are named one by one; more share
        // one entry (`claude, codex, cursor +7 ◐ watching`), so ten agents
        // fit one line.
        func group(_ names: [String], _ mark: String, _ word: String) -> [Screen.Span] {
            guard names.count > 3 else { return names.map { Screen.Span("\($0) \(mark) \(word)") } }
            let named = names.sorted().prefix(3).joined(separator: ", ")
            return [Screen.Span("\(named) +\(names.count - 3) \(mark) \(word)")]
        }
        return joined(
            group(agents.filter(\.guarding).map(\.name), ink.mark(.live), CommandVocabulary.PlannedWord.guarding)
                + group(agents.filter { !$0.guarding }.map(\.name), ink.mark(.watching), CommandVocabulary.PlannedWord.watching))
    }

    private func keys(_ model: StatusViewModel, ink: Ink) -> [Screen.Span] {
        let console = model.consoleConnected
            ? Screen.Span("console \(ink.mark(.live)) connected")
            : Screen.Span("console not connected", .detail)
        return joined([Screen.Span("\(grouped(model.secrets)) locked"), console])
    }

    /// `on · 3 stopped today   rv auto`: rv's on-device model.
    private func auto(_ auto: StatusAuto, ink: Ink) -> [Screen.Span] {
        let command = CommandVocabulary.Command.auto.invocation
        switch auto {
        case .on(let stopped):
            let count = "\(stopped) stopped today"
            return joined([Screen.Span("on"), Screen.Span(count, stopped > 0 ? .bad : .plain)])
                + [Screen.Span("   "), Screen.Span(command, .detail)]
        case .watching:
            return [Screen.Span("watching only   "), Screen.Span(command, .detail)]
        case .off:
            return [Screen.Span("off   "), Screen.Span("\(command) on", .detail)]
        }
    }

    // MARK: - Card and next

    /// `▌ ✕ rewrites history others pulled        claude · 4m ago`: the
    /// newest stop on a red bar (a would-stop on an amber one).
    private func card(_ last: StatusViewModel.Last, ink: Ink, width: Int) -> String {
        let stopped = last.verdict == .stopped
        let what = ink.mark(stopped ? .stopped : .watching) + " " + ink.name(last.what)
            + (stopped ? "" : ink.detail("  would stop"))
        let when = last.age == "now" ? "just now" : "\(last.age) ago"
        let right = ink.detail("\(last.agent) · \(when)")
        let used = 4 + Ink.visibleWidth(what) + Ink.visibleWidth(right)
        let gap = String(repeating: " ", count: max(3, width - used))
        return "  " + ink.bar(stopped ? .bad : .warn, what + gap + right)
    }

    /// `> See what rv saw today: rv log`, the command in blue.
    private func next(_ next: StatusViewModel.Next) -> Screen.Block {
        let hint = next.hint.hasPrefix("rv ") ? next.hint : next.hint.prefix(1).uppercased() + next.hint.dropFirst()
        return .next(hint, command: next.command)
    }

    // MARK: - Parts

    /// Spans joined by a grey `  ·  `.
    private func joined(_ parts: [Screen.Span]) -> [Screen.Span] {
        var out: [Screen.Span] = []
        for (index, part) in parts.enumerated() {
            if index > 0 { out += [Screen.Span("  "), Screen.Span("·", .detail), Screen.Span("  ")] }
            out.append(part)
        }
        return out
    }

    private func agents(_ count: Int) -> String {
        count == 1 ? "1 agent" : "\(count) agents"
    }

    /// `1,284`.
    private func grouped(_ value: Int) -> String {
        let digits = String(value.magnitude)
        var out = ""
        for (index, character) in digits.enumerated() {
            if index > 0, (digits.count - index) % 3 == 0 { out.append(",") }
            out.append(character)
        }
        return (value < 0 ? "-" : "") + out
    }
}
