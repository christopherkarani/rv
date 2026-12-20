import Foundation

/// The run page, as the approved mock draws it: a sentence that says what
/// the agent is doing, one line of facts, a timeline of this run's turns,
/// then the turns and the wall. From `splitWidth` the turns sit left and
/// the wall streams on the right; narrower, the wall's newest lines sit
/// under the turns.
extension TermRunScreen {
    /// This wide or wider: turns left, wall right.
    public static let splitWidth = 110
    /// The turns column when split.
    static let turnsWidth = 58
    /// Wall lines under the turns when stacked.
    static let stackedWall = 4

    static func page(_ canvas: inout TermCanvas, _ state: TermState, _ run: TermRun, calendar: Calendar) {
        let width = canvas.width
        let height = canvas.height
        canvas.segs(1, 0, [
            TermSpan("◆ rv", .fg, bold: true), TermSpan(" / ", .ghost), TermSpan(host(state), .soft), TermSpan(" / ", .ghost),
            TermSpan("run \(run.id)", .fg, bold: true),
        ])
        canvas.segs(width - 10, 0, [TermSpan("esc", .soft, bold: true), TermSpan(" back", .ghost)])
        canvas.put(0, 1, String(repeating: "─", count: width), .hair)
        canvas.segs(3, 3, aligned(sentence(run, state: state), right: sentenceRight(run, state: state), width: width - 6),
                    limit: width - 6)
        let steps = run.steps.isEmpty == false
        canvas.segs(3, 4, steps ? stepStats(run) : stats(run, state: state, width: width - 6), limit: width - 6)
        var top = 6
        if height >= 20, steps == false {
            canvas.segs(3, 6, timeline(run, state: state, width: width - 6), limit: width - 6)
            canvas.segs(3, 7, axis(run, state: state, width: width - 6), limit: width - 6)
            top = 9
        }
        let bottom = height - (state.message == nil ? 2 : 3)
        if let message = state.message {
            var line = [TermSpan(message.text, .fg)]
            if let command = message.command { line += [TermSpan("   > ", .mute), TermSpan(command, .go)] }
            canvas.segs(3, height - 2, line, limit: width - 6)
        }
        if steps {
            // What the agent did and what crossed the wall, as one timeline.
            let tail = TermGlance.paneTail(run, state: state)
            let room = bottom - top - (tail.isEmpty ? 0 : tail.count + 1)
            var lines = stepColumn(run, state: state, width: width - 6, room: room)
            if !tail.isEmpty { lines += [[]] + tail }
            for (offset, line) in lines.enumerated() where top + offset < bottom {
                canvas.segs(3, top + offset, line, limit: width - 6)
            }
        } else if width >= splitWidth {
            split(&canvas, state, run, top: top, bottom: bottom)
        } else {
            stacked(&canvas, state, run, top: top, bottom: bottom)
        }
        footer(&canvas, state, run, row: height - 1)
    }

    // MARK: - Layouts

    static func split(_ canvas: inout TermCanvas, _ state: TermState, _ run: TermRun, top: Int, bottom: Int) {
        let left = turnsColumn(run, state: state, width: turnsWidth, room: bottom - top)
        for (offset, line) in left.enumerated() where top + offset < bottom {
            canvas.segs(3, top + offset, line, limit: turnsWidth)
        }
        let rule = 3 + turnsWidth + 1
        for row in top..<bottom { canvas.put(rule, row, "│", .hair) }
        let x = rule + 2
        let wallWidth = canvas.width - x - 3
        canvas.segs(x, top, wallHeader(run, state: state, width: wallWidth), limit: wallWidth)
        let lines = wallLines(run, state: state)
        let room = max(0, bottom - top - 1)
        if lines.isEmpty {
            canvas.put(x, top + 1, "Nothing crossed the box wall yet.", .mute)
        }
        for (offset, line) in lines.suffix(room).enumerated() {
            canvas.segs(x, top + 1 + offset, wallLine(line, state: state, width: wallWidth, indent: false), limit: wallWidth)
        }
    }

    static func stacked(_ canvas: inout TermCanvas, _ state: TermState, _ run: TermRun, top: Int, bottom: Int) {
        let width = canvas.width - 6
        let wall = wallLines(run, state: state).suffix(stackedWall)
        let wallRows = 2 + max(1, wall.count)
        let turns = turnsColumn(run, state: state, width: width, room: bottom - top - wallRows)
        var y = top
        for line in turns where y < bottom - wallRows {
            canvas.segs(3, y, line, limit: width)
            y += 1
        }
        y = max(y, bottom - wallRows) + 1
        guard y < bottom else { return }
        canvas.segs(3, y, wallHeader(run, state: state, width: width), limit: width)
        y += 1
        if wall.isEmpty { canvas.put(3, y, "Nothing crossed the box wall yet.", .mute) }
        for line in wall where y < bottom {
            canvas.segs(3, y, wallLine(line, state: state, width: width, indent: false), limit: width)
            y += 1
        }
    }

    /// `Turns`, the steps (newest kept when room runs out), then what it
    /// is doing now and how its work comes home.
    static func turnsColumn(_ run: TermRun, state: TermState, width: Int, room: Int) -> [[TermSpan]] {
        let own = run.ownTurns.count
        let header: [TermSpan] = [TermSpan("Turns", .fg, bold: true),
                                  TermSpan(own == 0 ? "" : "  \(own) done", .mute)]
        let tail = TermGlance.paneTail(run, state: state)
        let steps = stepLines(run, state: state, width: width, inline: false)
        let space = max(1, room - 1 - (tail.isEmpty ? 0 : tail.count + 1))
        var out = [header] + steps.suffix(space)
        if !tail.isEmpty { out += [[]] + tail }
        return out
    }

    // MARK: - The wall

    static func wallLines(_ run: TermRun, state: TermState) -> [TermWallLine] {
        run.lines.filter { !state.stopsOnly || $0.verdict != .ran }
    }

    static func wallHeader(_ run: TermRun, state: TermState, width: Int) -> [TermSpan] {
        let right: [TermSpan] = run.isRunning
            ? [TermSpan("●", .ok), TermSpan(" live", .mute)]
            : [TermSpan("\(run.lines.count) \(run.lines.count == 1 ? "line" : "lines")", .mute)]
        return aligned([TermSpan("Wall", .fg, bold: true), TermSpan("  what crossed the box wall", .mute)]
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
                return [TermSpan("◌ ", .watch), TermSpan("A box run", .fg), place, TermSpan(" never finished", .fg)]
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
