import Foundation
import enum RVDomain.PathText

/// Glance, as agreed in "rv term direction" (20 Dec): what's happening
/// now. One sentence, today's counts from the one tally (`TermCounts`), a
/// live card for each working agent with its last three steps, then
/// earlier runs one line each, numbered like `rv log` and named by their
/// prompt. The picked finished run opens a short preview in place: there
/// is no side pane. The 30-minute strip sits at the bottom.
///
///     2 agents are working.  Nothing needs you.
///     Today   279 commands  ·  ✕ 2 stopped  ·  ◐ 9 would stop
///
///     Working
///     1  ● claude   rv-app      turn 4  "make the settings sheet match"   12m · 45 cmds · ✕ 0
///           ✓ swift build                                                   3.1s
///           ✎ Sources/Settings/SheetView.swift                            +24 −6
///           ⠋ thinking about the preview layout
///
///     Earlier
///     3  opencode  qa-b10-oc  "add a dark mode toggle"    04:21 · 8m   22 cmds   ✕ 1   6 files landed
enum TermGlance {
    /// Box runs that never finished, listed at most.
    static let strandedShown = 5
    /// Finished runs listed at most; Glance shows as many as fit.
    static let earlierShown = 10
    /// Steps a live card shows.
    static let cardSteps = 3
    /// Wide enough for the count columns on a run line.
    static let wideWidth = 100

    static func draw(_ canvas: inout TermCanvas, _ state: TermState, top: Int, room: Int) {
        let width = canvas.width
        let bottom = top + room
        var y = top + 1
        let sentence = TermScreen.sentence(state, width: width)
        canvas.segs(3, y, sentence.head, limit: width - 6)
        canvas.segs(3, y + 1, sentence.sub, limit: width - 6)
        y += 3
        // The tally stays on Glance when the line under the headline is
        // the command it names: one set of numbers, always in view.
        if sentence.sub.first?.text != TermScreen.todayLabel {
            canvas.segs(3, y - 1, [TermSpan(TermScreen.todayLabel, .mute)] + state.today.spans(fitting: width - 6 - TermScreen.todayLabel.count),
                        limit: width - 6)
            y += 1
        }
        // What agents spent today, under the tally (`rv usage`).
        if let spend = state.spend {
            canvas.segs(3, y - 1, spend.row(width: width - 6), limit: width - 6)
            y += 1
        }
        let groups = state.glanceGroups
        let stripTop = bottom - TermActivity.height(width: width)
        let listBottom = stripTop - 1
        let numbers = state.runNumbers
        var index = 0
        if !groups.live.isEmpty, y < listBottom {
            canvas.put(3, y, "Working", .mute)
            y += 1
            // Cards shrink to their top line when room runs short.
            let others = groups.past.isEmpty ? 0 : min(groups.past.count, 3) + 2
            let full = listBottom - y - others >= groups.live.count * (cardSteps + 3)
            for run in groups.live where y < listBottom {
                y = card(&canvas, run, state: state, number: numbers[run.id], y: y, bottom: listBottom,
                         selected: index == state.glanceRunIndex, full: full)
                index += 1
            }
        }
        if !groups.past.isEmpty, y + 1 < listBottom {
            canvas.put(3, y, groups.live.isEmpty ? "Earlier" : "Earlier today", .mute)
            y += 1
            for run in groups.past where y < listBottom {
                let selected = index == state.glanceRunIndex
                if selected { canvas.fill(1, y, width - 2, 1, .sel) }
                canvas.segs(1, y, runLine(run, state: state, number: numbers[run.id], selected: selected, width: width - 4),
                            limit: width - 2)
                y += 1
                if selected {
                    for line in preview(run, state: state, number: numbers[run.id], width: width - 12) where y < listBottom {
                        canvas.fill(1, y, width - 2, 1, .sel)
                        canvas.segs(9, y, line, limit: width - 12)
                        y += 1
                    }
                }
                index += 1
            }
        }
        TermActivity.draw(&canvas, state, y: stripTop)
    }

    // MARK: - A live card

    /// One working agent: who, where, the turn and its prompt, then its last
    /// steps and what it is doing now. A thin red edge once rv stopped
    /// something in it. Returns the next free row.
    static func card(
        _ canvas: inout TermCanvas, _ run: TermRun, state: TermState, number: Int?, y top: Int, bottom: Int,
        selected: Bool, full: Bool
    ) -> Int {
        let width = canvas.width
        // Every line ends three columns in, like Today and the strip.
        var lines = [cardHead(run, state: state, number: number, width: width - 6)]
        if full {
            lines += cardSteps(run, state: state, width: width - 12).map { [TermSpan("      ")] + $0 }
            // A command already spinning in the steps says what it's doing.
            if !(run.isRunning && run.currentStep?.kind == .run) {
                lines.append([TermSpan("      ")] + nowLine(run, state: state, width: width - 12))
            }
        }
        var y = top
        for line in lines where y < bottom {
            if selected { canvas.fill(1, y, width - 2, 1, .sel) }
            if run.stops > 0 { canvas.put(1, y, "▎", .stop) }
            canvas.segs(3, y, line, limit: width - 4)
            y += 1
        }
        return full ? y + 1 : y
    }

    /// `1  ● claude   rv-app   turn 4  "make the sheet match"      12m · 45 cmds · ✕ 0 · ◐ 2`
    static func cardHead(_ run: TermRun, state: TermState, number: Int?, width: Int) -> [TermSpan] {
        let mark: TermSpan = run.status == .idle ? TermSpan("○ ", .mute) : TermSpan("● ", .ok)
        let prompt = run.stepTurns.last?.prompt
        var right = [TermSpan(TermRunScreen.duration(run.duration(now: state.now)), .mute)]
        if width >= wideWidth {
            if run.stepTotals.commands > 0 { right.append(TermSpan(" · \(run.stepTotals.commands) cmds", .mute)) }
            right += [TermSpan("  ·  ", .ghost),
                      TermSpan("✕ \(run.stops)", run.stops > 0 ? .stop : .ghost)]
            let would = run.lines.filter { $0.verdict == .wouldStop }.count
            if would > 0 { right += [TermSpan("  ◐ \(would)", .watch)] }
            if let money = state.spend?.runs[run.id] { right += [TermSpan("  ·  ", .ghost), TermSpan(money, .fg)] }
        }
        var left = [TermSpan(TermScreen.pad(number.map(String.init) ?? "", 3), .mute), mark,
                    TermSpan(TermScreen.pad(run.facts.agent, 9), .fg, bold: true),
                    TermSpan(TermScreen.pad(TermScreen.fit(place(run), 14), 15), .soft),
                    TermSpan(TermScreen.pad("turn \(run.turnNumber)", 8), .mute)]
        if let prompt {
            let room = width - TermScreen.length(left) - TermScreen.length(right) - 3
            if room > 8 { left.append(TermSpan(TermScreen.fit("\u{201C}\(prompt)\u{201D}", room), .fg)) }
        }
        return TermRunScreen.aligned(left, right: right, width: width)
    }

    /// The newest steps of the turn in progress (or the last turn), as
    /// short lines: `✓ swift build   3.1s`, `✎ Sheet.swift  +24 −6`, a stop
    /// at the box's edge in red. Commands, edits and stops; reads fold.
    static func cardSteps(_ run: TermRun, state: TermState, width: Int) -> [[TermSpan]] {
        var items: [[TermSpan]] = []
        if let turn = run.stepTurns.last {
            for item in TermRunScreen.items(turn, next: nil, run: run, state: state) {
                if let line = stepLine(item, run: run, state: state, width: width) { items.append(line) }
            }
        } else {
            // An older box keeps no steps: its edge is all rv saw.
            for line in run.currentLines.isEmpty ? run.lines : run.currentLines {
                items.append(edgeLine(line, width: width))
            }
        }
        return Array(items.suffix(cardSteps))
    }

    /// One short step line, or nil for what a card leaves out (reads,
    /// said, an edge line that went through).
    static func stepLine(_ item: TermRunScreen.StepItem, run: TermRun, state: TermState, width: Int) -> [TermSpan]? {
        switch item {
        case .reads:
            return nil
        case .wall(let line):
            return line.verdict == .ran ? nil : edgeLine(line, width: width)
        case .step(let step):
            switch step.kind {
            case .run:
                let (mark, right): (TermSpan, [TermSpan]) = if step.isOpen {
                    run.isRunning ? (TermSpan(TermRunScreen.spin(state.now) + " ", .watch), []) : (TermSpan("· ", .ghost), [])
                } else if step.ok == false {
                    (TermSpan("✕ ", .stop), [TermSpan(step.exitCode.map { "exit \($0)" } ?? "failed", .stop)])
                } else {
                    (TermSpan("✓ ", .ok), [TermSpan(TermRunScreen.duration(step.took ?? 0), .mute)])
                }
                let room = width - 2 - TermScreen.length(right) - 2
                return TermRunScreen.aligned([mark, TermSpan(TermScreen.fit(step.subject, room), .soft)], right: right, width: width)
            case .edit, .write:
                var right: [TermSpan] = []
                if let added = step.added, added > 0 { right.append(TermSpan("+\(added)", .mute)) }
                if let removed = step.removed, removed > 0 { right.append(TermSpan(" −\(removed)", .mute)) }
                if step.kind == .write, step.added == nil { right = [TermSpan("new", .mute)] }
                let room = width - 2 - TermScreen.length(right) - 2
                return TermRunScreen.aligned([TermSpan("✎ ", .mute), TermSpan(TermScreen.fit(step.subject, room), .soft)],
                                             right: right, width: width)
            default:
                return nil
            }
        }
    }

    /// A line from the box's edge, in plain words: `✕ asked for a key rv
    /// doesn't hold`, `✓ used OPENAI_API_KEY → api.openai.com`.
    static func edgeLine(_ line: TermWallLine, width: Int) -> [TermSpan] {
        let words = TermRunScreen.edgeWords(line)
        let mark: TermSpan = switch line.verdict {
        case .ran: TermSpan("✓ ", .ok)
        case .wouldStop: TermSpan("◐ ", .watch)
        case .stopped, .failed: TermSpan("✕ ", .stop)
        }
        let right = [TermSpan(words.detail, line.verdict == .stopped ? .stop : .mute)]
        let room = width - 2 - TermScreen.length(right) - 2
        return TermRunScreen.aligned([mark, TermSpan(TermScreen.fit(words.text, room), line.verdict == .stopped ? .stop : .soft)],
                                     right: right, width: width)
    }

    /// `⠋ running swift build`, `⠋ thinking about "…"`, `○ waiting for your prompt`.
    static func nowLine(_ run: TermRun, state: TermState, width: Int) -> [TermSpan] {
        if run.status == .idle { return [TermSpan("○ ", .mute), TermSpan("waiting for your prompt", .mute)] }
        let spin = TermSpan(TermRunScreen.spin(state.now) + " ", .mute)
        if let doing = TermRunScreen.doing(run) { return [spin, TermSpan(TermScreen.fit(doing, width - 2), .mute)] }
        if let turn = run.stepTurns.last, turn.ended == nil, let prompt = turn.prompt {
            return [spin, TermSpan(TermScreen.fit("thinking about \u{201C}\(prompt)\u{201D}", width - 2), .mute)]
        }
        return [spin, TermSpan("working", .mute)]
    }

    // MARK: - A finished run

    /// `3  opencode  qa-b10-oc  "add a dark mode toggle"   04:21 · 8m   22 cmds   ✕ 1   6 files landed`
    static func runLine(_ run: TermRun, state: TermState, number: Int?, selected: Bool, width: Int) -> [TermSpan] {
        let wide = width >= wideWidth
        var right: [TermSpan] = [TermSpan(TermScreen.pad(when(run, state: state), 15), .mute)]
        if wide {
            let commands = run.stepTotals.commands
            right.append(TermSpan(TermScreen.pad(commands > 0 ? "\(commands) cmds" : "", 10), .mute))
            right.append(TermSpan(TermScreen.pad("✕ \(run.stops)", 6), run.stops > 0 ? .stop : .ghost))
            // What each run cost, once rv counted any.
            if let runs = state.spend?.runs, !runs.isEmpty {
                let money = runs[run.id] ?? ""
                right.append(TermSpan(String(repeating: " ", count: max(0, 9 - money.count)) + money + " ", .fg))
            }
        }
        // Right-aligned, so the list ends on the same edge as the cards.
        let words = outcome(run)
        right.append(TermSpan(String(repeating: " ", count: max(0, 17 - words.count)) + words,
                              run.endedOnError != nil ? .stop : .mute))
        var left = [TermSpan(selected ? "› " : "  ", .fg, bold: true), TermSpan(TermScreen.pad(number.map(String.init) ?? "", 5), .mute),
                    TermSpan(TermScreen.pad(run.facts.agent, 10), selected ? .fg : .soft, bold: selected),
                    TermSpan(TermScreen.pad(TermScreen.fit(place(run), 14), 15), .soft)]
        let room = width - TermScreen.length(left) - TermScreen.length(right) - 2
        if let prompt = run.stepTurns.first?.prompt, room > 8 {
            left.append(TermSpan(TermScreen.fit("\u{201C}\(prompt)\u{201D}", room), selected ? .fg : .soft))
        }
        return TermRunScreen.aligned(left, right: right, width: width)
    }

    /// `04:21 · 8m`, or `2h ago` for one from an earlier day.
    static func when(_ run: TermRun, state: TermState) -> String {
        let took = run.duration(now: state.now)
        let length = took < 60 ? "\(Int(took))s" : took < 3_600 ? "\(Int(took / 60))m" : "\(Int(took / 3_600))h"
        if state.calendar.isDate(run.facts.started, inSameDayAs: state.now) {
            return TermScreen.clock(run.facts.started, calendar: state.calendar, seconds: false) + " · " + length
        }
        return TermScreen.ago(run.facts.started, state.now)
    }

    /// What came of it: `6 files landed`, `nothing landed`, `didn't finish`,
    /// `ended on an error`.
    static func outcome(_ run: TermRun) -> String {
        if run.facts.stranded { return "didn't finish" }
        if run.endedOnError != nil { return "ended on an error" }
        guard let landing = run.landing else {
            // No landing on record (an older box): say what changed, never
            // that nothing landed.
            let files = run.files
            return files == 0 ? "nothing landed" : files == 1 ? "1 file changed" : "\(files) files changed"
        }
        guard landing.files > 0 else { return "nothing landed" }
        return landing.files == 1 ? "1 file landed" : "\(landing.files) files landed"
    }

    /// The picked finished run, in a few lines under it: what rv stopped,
    /// what left the box, what landed, and how to open it.
    static func preview(_ run: TermRun, state: TermState, number: Int?, width: Int) -> [[TermSpan]] {
        var lines: [[TermSpan]] = []
        for line in run.lines where line.verdict == .stopped {
            lines.append(TermRunScreen.aligned(
                [TermSpan("✕ ", .stop), TermSpan(TermScreen.fit(TermRunScreen.edgeWords(line).text, width - 14), .stop)],
                right: [TermSpan(TermScreen.clock(line.time, calendar: state.calendar, seconds: true), .mute)], width: width))
        }
        let keys = run.lines.filter { $0.kind == .key && $0.verdict == .ran }
        for line in keys.prefix(1) { lines.append(edgeLine(line, width: width)) }
        let sites = run.lines.filter { $0.kind == .net && $0.verdict == .ran }.map(\.subject)
        if !sites.isEmpty {
            let shown = sites.prefix(3).joined(separator: ", ") + (sites.count > 3 ? ", +\(sites.count - 3)" : "")
            lines.append(TermRunScreen.aligned([TermSpan("✓ ", .ok), TermSpan(TermScreen.fit("reached " + shown, width - 16), .soft)],
                                               right: [TermSpan("first time", .mute)], width: width))
        }
        if let said = run.stepTurns.last?.said {
            let error = run.endedOnError != nil
            lines.append([TermSpan(error ? "✕ " : "· ", error ? .stop : .ghost),
                          TermSpan(TermScreen.fit((error ? "" : "said ") + "\u{201C}\(said)\u{201D}", width - 2), error ? .stop : .mute)])
        }
        if run.steps.isEmpty {
            lines.append([TermSpan("· ", .ghost), TermSpan("rv kept no steps for this run.", .mute)])
        }
        lines = Array(lines.prefix(4))
        var keysLine = [TermSpan("⏎", .soft, bold: true), TermSpan(" open " + (number.map { "run \($0)" } ?? "run"), .mute)]
        if run.facts.stranded {
            keysLine += [TermSpan("     h", .soft, bold: true), TermSpan(" land its files", .mute)]
        } else {
            keysLine += [TermSpan("     e", .soft, bold: true), TermSpan(" reopen in its box", .mute)]
        }
        lines.append(keysLine)
        return lines
    }

    /// The run's folder, by its last name.
    static func place(_ run: TermRun) -> String {
        let home = TermRunScreen.home(run.facts.project)
        let name = PathText.lastComponent(home)
        return name.isEmpty ? home : name
    }
}

/// Glance's runs, in the order ↑↓ moves through them.
public struct TermGlanceGroups: Equatable, Sendable {
    public var live: [TermRun]
    /// Box runs that never finished, newest first, at most
    /// `TermGlance.strandedShown`.
    public var stranded: [TermRun]
    public var strandedTotal: Int
    /// Finished runs from the last week, newest first, at most
    /// `TermGlance.earlierShown`.
    public var earlier: [TermRun]

    /// Finished runs, stranded or not, newest first: Glance lists them as
    /// one list.
    public var past: [TermRun] { (stranded + earlier).sorted { $0.facts.started > $1.facts.started } }

    public var all: [TermRun] { live + past }
}
