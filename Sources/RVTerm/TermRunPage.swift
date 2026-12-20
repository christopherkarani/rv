import Foundation

/// The run page, as agreed in "rv term direction": one run's story. Its
/// number and what the agent is doing, the prompt, one line of counts,
/// then the turns on the left and, on the right, what left the box and
/// what landed. Narrower than `splitWidth` the box's edge sits under the
/// turns.
///
///     run 3  ✓ opencode finished in ~/qa-b10-oc          in a micro-VM · 04:14 – 04:22 · 8m
///     "add a dark mode toggle to the settings page"
///     22 commands · ✕ 1 stopped · 6 files landed · 1 key used
///
///     Turns                                          │ Left the box
///     ▸ ✓ turn 1  "add a dark mode toggle"   …       │ ✓ used OPENROUTER_API_KEY → openrouter.ai
///     ▾ ✓ turn 2  "make it remember"                 │ ✕ asked for a key rv doesn't hold   refused
///         14:20:09  run    npm test   ✓  6.2s        │
///                                                    │ Landed in ~/qa-b10-oc
///                                                    │ 6 files · +35 −11
extension TermRunScreen {
    /// This wide or wider: turns left, the box's edge right.
    public static let splitWidth = 110
    /// The turns column when split.
    static let turnsWidth = 72
    /// Edge lines under the turns when stacked.
    static let stackedWall = 4

    static func page(_ canvas: inout TermCanvas, _ state: TermState, _ run: TermRun, calendar: Calendar) {
        let width = canvas.width
        let height = canvas.height
        let name = state.runName(run)
        TermScreen.topBar(&canvas, state, calendar: calendar, crumb: name)
        canvas.segs(3, 3, aligned([TermSpan(name + "  ", .fg, bold: true)] + sentence(run, state: state),
                                  right: facts(run, state: state), width: width - 6), limit: width - 6)
        var top = 4
        if let prompt = run.stepTurns.first?.prompt {
            canvas.put(3, top, TermScreen.fit("\u{201C}\(prompt)\u{201D}", width - 6), .soft)
            top += 1
        }
        canvas.segs(3, top, summary(run), limit: width - 6)
        top += 2
        let bottom = height - (state.message == nil ? 2 : 3)
        if let message = state.message {
            var line = [TermSpan(message.text, .fg)]
            if let command = message.command { line += [TermSpan("   > ", .mute), TermSpan(command, .go)] }
            canvas.segs(3, height - 2, line, limit: width - 6)
        }
        if width >= splitWidth {
            split(&canvas, state, run, top: top, bottom: bottom)
        } else {
            stacked(&canvas, state, run, top: top, bottom: bottom)
        }
        footer(&canvas, state, run, row: height - 1)
    }

    /// `in a micro-VM · 04:14 – 04:22 · 8m`; `in a micro-VM · turn 3 · 4m 10s` live.
    static func facts(_ run: TermRun, state: TermState) -> [TermSpan] {
        let wall = run.facts.wall == "box" ? "in a box" : "in a " + run.facts.wall
        let took = duration(run.duration(now: state.now))
        if run.isRunning { return [TermSpan("\(wall) · turn \(run.turnNumber) · \(took)", .mute)] }
        let from = TermScreen.clock(run.facts.started, calendar: state.calendar, seconds: false)
        let to = run.facts.ended.map { TermScreen.clock($0, calendar: state.calendar, seconds: false) } ?? "…"
        return [TermSpan("\(wall) · \(from) – \(to) · \(took)", .mute)]
    }

    /// `22 commands · ✕ 1 stopped · 6 files landed · 1 key used`.
    static func summary(_ run: TermRun) -> [TermSpan] {
        let totals = run.stepTotals
        var out = [TermSpan(totals.commands == 1 ? "1 command" : "\(totals.commands) commands", .mute)]
        if totals.failed > 0 { out.append(TermSpan(" (\(totals.failed) failed)", .mute)) }
        func dot() { out.append(TermSpan("  ·  ", .ghost)) }
        dot()
        out.append(TermSpan("✕ \(run.stops) stopped", run.stops > 0 ? .stop : .ghost))
        let would = run.lines.filter { $0.verdict == .wouldStop }.count
        if would > 0 {
            dot()
            out.append(TermSpan("◐ \(would) would stop", .watch))
        }
        dot()
        if run.isRunning {
            out.append(TermSpan(totals.files == 1 ? "1 file so far" : "\(totals.files) files so far", .mute))
        } else {
            out.append(TermSpan(TermGlance.outcome(run), run.endedOnError != nil ? .stop : .mute))
        }
        if run.keys > 0 {
            dot()
            out.append(TermSpan(run.keys == 1 ? "1 key used" : "\(run.keys) keys used", .mute))
        }
        return out
    }

    // MARK: - Layouts

    static func split(_ canvas: inout TermCanvas, _ state: TermState, _ run: TermRun, top: Int, bottom: Int) {
        let leftWidth = min(turnsWidth, (canvas.width - 6) * 3 / 5)
        let left = turnsColumn(run, state: state, width: leftWidth, room: bottom - top)
        for (offset, line) in left.enumerated() where top + offset < bottom {
            canvas.segs(3, top + offset, line, limit: leftWidth)
        }
        let rule = 3 + leftWidth + 1
        for row in top..<bottom { canvas.put(rule, row, "│", .hair) }
        let x = rule + 2
        let rightWidth = canvas.width - x - 3
        let land = landedLines(run, state: state, width: rightWidth)
        let edgeRoom = max(1, bottom - top - 1 - land.count - 1)
        var y = top
        canvas.segs(x, y, edgeHeader(run, width: rightWidth), limit: rightWidth)
        y += 1
        let edges = edgeRows(run, state: state, width: rightWidth)
        for line in edges.suffix(edgeRoom) where y < bottom {
            canvas.segs(x, y, line, limit: rightWidth)
            y += 1
        }
        y += 1
        for line in land where y < bottom {
            canvas.segs(x, y, line, limit: rightWidth)
            y += 1
        }
    }

    static func stacked(_ canvas: inout TermCanvas, _ state: TermState, _ run: TermRun, top: Int, bottom: Int) {
        let width = canvas.width - 6
        let edges = edgeRows(run, state: state, width: width).suffix(stackedWall)
        let land = landedLines(run, state: state, width: width)
        let edgeRows = 2 + edges.count + (land.isEmpty ? 0 : land.count + 1)
        let turns = turnsColumn(run, state: state, width: width, room: max(3, bottom - top - edgeRows))
        var y = top
        for line in turns where y < bottom - edgeRows {
            canvas.segs(3, y, line, limit: width)
            y += 1
        }
        y = max(y, bottom - edgeRows) + 1
        guard y < bottom else { return }
        canvas.segs(3, y, edgeHeader(run, width: width), limit: width)
        y += 1
        for line in edges where y < bottom {
            canvas.segs(3, y, line, limit: width)
            y += 1
        }
        y += 1
        for line in land where y < bottom {
            canvas.segs(3, y, line, limit: width)
            y += 1
        }
    }

    /// `Turns`, then each turn titled by its prompt with the newest open;
    /// a box that kept no steps shows its turns from the box's own marks.
    static func turnsColumn(_ run: TermRun, state: TermState, width: Int, room: Int) -> [[TermSpan]] {
        if run.steps.isEmpty == false {
            return [[TermSpan("Turns", .fg, bold: true)]] + stepColumn(run, state: state, width: width, room: room - 1)
        }
        let own = run.ownTurns.count
        let header: [TermSpan] = [TermSpan("Turns", .fg, bold: true), TermSpan(own == 0 ? "" : "  \(own) done", .mute)]
        let steps = stepLines(run, state: state, width: width, inline: false)
        return [header] + steps.suffix(max(1, room - 1))
    }

    // MARK: - The box's edge and what landed

    /// `Left the box` and how many lines, or `● live`.
    static func edgeHeader(_ run: TermRun, width: Int) -> [TermSpan] {
        let right: [TermSpan] = run.isRunning ? [TermSpan("●", .ok), TermSpan(" live", .mute)] : []
        return aligned([TermSpan("Left the box", .fg, bold: true)], right: right, width: width)
    }

    /// Each thing that left the box, in plain words, oldest first.
    static func edgeRows(_ run: TermRun, state: TermState, width: Int) -> [[TermSpan]] {
        let lines = wallLines(run, state: state)
        guard !lines.isEmpty else { return [[TermSpan(run.isRunning ? "Nothing yet." : "Nothing left the box.", .mute)]] }
        return lines.map { TermGlance.edgeLine($0, width: width) }
    }

    /// What landed in the folder, or will: `Landed in ~/qa-b10-oc` and its
    /// numbers, with how to take it back.
    static func landedLines(_ run: TermRun, state: TermState, width: Int) -> [[TermSpan]] {
        let place = home(run.facts.project)
        if run.isRunning {
            var lines: [[TermSpan]] = [[TermSpan("Lands in \(place)", .fg, bold: true), TermSpan("  when it ends", .mute)]]
            let names = (run.facts.current?.names ?? []).prefix(4)
            for name in names { lines.append([TermSpan("✎ ", .mute), TermSpan(TermScreen.fit(name, width - 2), .soft)]) }
            return lines
        }
        if run.facts.stranded {
            return [[TermSpan("Didn't finish", .fg, bold: true)],
                    [TermSpan("Its files may still be in the box.", .mute)],
                    [TermSpan("h", .soft, bold: true), TermSpan(" lands them in \(place)", .mute)]]
        }
        guard let landing = run.landing, landing.files > 0 else {
            return [[TermSpan("Nothing landed", .fg, bold: true), TermSpan("  in \(place)", .mute)]]
        }
        let after = run.facts.ended.map { max(0, landing.landed.timeIntervalSince($0)) }
        var head = [TermSpan("Landed in \(place)", .fg, bold: true)]
        if let after { head.append(TermSpan("  \(duration(after)) after it ended", .mute)) }
        return [head,
                [TermSpan(landing.files == 1 ? "1 file" : "\(landing.files) files", .soft),
                 TermSpan("  +\(landing.added) −\(landing.removed)", .mute)],
                [TermSpan("↶ ", .back), TermSpan("rv undo", .go), TermSpan(" takes it all back", .mute)]]
    }

    // MARK: - The wall

    static func wallLines(_ run: TermRun, state: TermState) -> [TermWallLine] {
        run.lines.filter { !state.stopsOnly || $0.verdict != .ran }
    }

    static func wallHeader(_ run: TermRun, state: TermState, width: Int) -> [TermSpan] {
        let right: [TermSpan] = run.isRunning
            ? [TermSpan("●", .ok), TermSpan(" live", .mute)]
            : [TermSpan("\(run.lines.count) \(run.lines.count == 1 ? "line" : "lines")", .mute)]
        return aligned([TermSpan("Left the box", .fg, bold: true)]
            + (state.stopsOnly ? [TermSpan(" · stops only", .watch)] : []), right: right, width: width)
    }

    // MARK: - The top

    /// `⠋ claude is working in ~/rv_test`.
    static func sentence(_ run: TermRun, state: TermState) -> [TermSpan] {
        let agent = TermSpan(run.facts.agent, .fg, bold: true)
        let place = TermSpan(" in " + home(run.facts.project), .fg)
        switch run.status {
        case .working, .running:
            if let doing = doing(run) {
                return [TermSpan(spin(state.now) + " ", .watch), agent, TermSpan(" is " + TermScreen.fit(doing, 48), .fg), place]
            }
            return [TermSpan(spin(state.now) + " ", .watch), agent,
                    TermSpan(run.status == .working ? " is working" : " is running", .fg), place]
        case .idle: return [TermSpan("○ ", .mute), agent, TermSpan(" is waiting for your prompt", .fg), place]
        case .finished:
            if run.facts.stranded {
                return [TermSpan("◌ ", .watch), agent, TermSpan(" didn't finish", .fg), place]
            }
            if run.endedOnError != nil {
                return [TermSpan("✕ ", .stop, bold: true), agent, TermSpan(" ended on an error", .fg), place]
            }
            return [TermSpan("✓ ", .ok, bold: true), agent, TermSpan(" finished", .fg), place]
        }
    }

    /// `turn 5 · 15m 02s`; `4 turns · 11m 59s` once finished.
    static func sentenceRight(_ run: TermRun, state: TermState) -> [TermSpan] {
        let took = duration(run.duration(now: state.now))
        if run.steps.isEmpty == false {
            let turns = run.stepTurns.count
            return run.isRunning ? [TermSpan("turn \(max(1, turns))", .fg), TermSpan(" · " + took, .mute)]
                : [TermSpan("\(turns) \(turns == 1 ? "turn" : "turns")", .fg), TermSpan(" · " + took, .mute)]
        }
        if run.isRunning {
            return [TermSpan("turn \(run.turnNumber)", .fg), TermSpan(" · " + took, .mute)]
        }
        let own = run.ownTurns.count
        return [TermSpan("\(own) \(own == 1 ? "turn" : "turns")", .fg), TermSpan(" · " + took, .mute)]
    }

    /// `micro-VM · run c3ae4 · started 23:38 · 3 files so far · 3 sites · 1 key · 0 stopped`;
    /// in a narrow window the run's id (already in the breadcrumb) goes first.
    static func stats(_ run: TermRun, state: TermState, width: Int) -> [TermSpan] {
        var parts = [run.facts.wall, "run \(run.id)",
                     "started " + TermScreen.clock(run.facts.started, calendar: state.calendar, seconds: false),
                     (run.files == 1 ? "1 file" : "\(run.files) files") + (run.isRunning ? " so far" : " changed"),
                     run.sites == 1 ? "1 site" : "\(run.sites) sites", run.keys == 1 ? "1 key" : "\(run.keys) keys"]
        let stopped = TermSpan("\(run.stops) stopped", run.stops > 0 ? .stop : .mute, bold: run.stops > 0)
        if parts.joined(separator: " · ").count + 3 + stopped.text.count > width { parts.remove(at: 1) }
        return [TermSpan(parts.joined(separator: " · ") + " · ", .mute), stopped]
    }

    // MARK: - The timeline

    /// One cell per slice of the run: a turn is a grey block, waiting is
    /// `·`, the turn in progress grows in amber with a moving head, and a
    /// turn that just finished glows green while it is lit.
    static func timeline(_ run: TermRun, state: TermState, width: Int) -> [TermSpan] {
        guard width > 4 else { return [] }
        var cells = Array(repeating: ("·", TermInk.ghost), count: width)
        for (index, (turn, from, to)) in blocks(run, state: state, width: width).enumerated() {
            let lit = turn.map { if case .lit = state.reveal.phase(of: $0, runtime: run.facts.runtime, now: state.now) { true } else { false } }
            // Turns side by side alternate shade, so each reads as its own.
            let shade: TermInk = lit == true ? .ok : index % 2 == 0 ? .mute : .soft
            for column in from..<to {
                cells[column] = turn == nil ? ("▓", .watch) : ("█", shade)
            }
            if turn == nil, to - 1 >= from {
                let heads = ["░", "▒", "▓"]
                let frame = Int((state.now.timeIntervalSinceReferenceDate * 6).rounded(.down)) % heads.count
                cells[to - 1] = (heads[max(0, frame)], .watch)
            }
        }
        var spans: [TermSpan] = []
        for (char, ink) in cells {
            if let last = spans.last, last.ink == ink {
                spans[spans.count - 1].text += char
            } else {
                spans.append(TermSpan(char, ink))
            }
        }
        return spans
    }

    /// Turn numbers under their blocks.
    static func axis(_ run: TermRun, state: TermState, width: Int) -> [TermSpan] {
        var row = Array(repeating: Character(" "), count: width)
        var inks = Array(repeating: TermInk.ghost, count: width)
        var free = 0
        let next = (run.facts.turns.last?.number ?? 0) + 1
        for (turn, from, _) in blocks(run, state: state, width: width) {
            let label = Array(String(turn?.number ?? next))
            guard from >= free, from + label.count <= width else { continue }
            for (offset, char) in label.enumerated() {
                row[from + offset] = char
                inks[from + offset] = turn == nil ? .watch : .ghost
            }
            free = from + label.count + 1
        }
        var spans: [TermSpan] = []
        for (char, ink) in zip(row, inks) {
            if let last = spans.last, last.ink == ink {
                spans[spans.count - 1].text.append(char)
            } else {
                spans.append(TermSpan(String(char), ink))
            }
        }
        return spans
    }

    /// Columns of this run's turns, oldest first; a nil turn is the one in
    /// progress. Each block is at least one cell wide.
    static func blocks(_ run: TermRun, state: TermState, width: Int) -> [(TermTurn?, Int, Int)] {
        let start = run.facts.started
        let end = run.facts.ended ?? state.now
        let total = max(1, end.timeIntervalSince(start))
        func column(_ time: Date) -> Int {
            min(width, max(0, Int((time.timeIntervalSince(start) / total * Double(width)).rounded(.down))))
        }
        var out: [(TermTurn?, Int, Int)] = []
        for turn in run.ownTurns {
            let from = min(width - 1, column(max(run.began(turn), start)))
            out.append((turn, from, max(from + 1, column(turn.ended))))
        }
        if run.isRunning, run.facts.current?.state == .busy {
            let since = max(run.facts.current?.since ?? run.facts.turns.last?.ended ?? start, start)
            let from = min(width - 1, column(since))
            out.append((nil, from, max(from + 1, width)))
        }
        return out
    }

    // MARK: - Motion

    /// `text` with a bright band sweeping across it, `elapsed` seconds
    /// into `TermReveal.shimmer`.
    static func shimmer(_ text: String, elapsed: TimeInterval) -> [TermSpan] {
        let chars = Array(text)
        let head = elapsed / TermReveal.shimmer * Double(chars.count + 4) - 2
        return chars.enumerated().map { index, char in
            let distance = abs(Double(index) - head)
            return distance < 1 ? TermSpan(String(char), .fg, bold: true)
                : distance < 2.5 ? TermSpan(String(char), .soft, bold: true) : TermSpan(String(char), .ok)
        }
    }
}
