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
        // While it runs, the turn it is on (as its Glance card shows);
        // once finished, the prompt that named it.
        if let prompt = run.isRunning ? run.stepTurns.last(where: { $0.prompt != nil })?.prompt : run.stepTurns.first?.prompt {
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
        var out: [TermSpan] = []
        func dot() { if !out.isEmpty { out.append(TermSpan("  ·  ", .ghost)) } }
        // A box that kept no steps has no command count to show, not zero.
        if totals.commands > 0 || !run.steps.isEmpty {
            out.append(TermSpan(totals.commands == 1 ? "1 command" : "\(totals.commands) commands", .mute))
            if totals.failed > 0 { out.append(TermSpan(" (\(totals.failed) failed)", .mute)) }
        }
        dot()
        // No ✕ beside a zero: a red mark reads as a stop even in grey.
        out.append(run.stops > 0 ? TermSpan("✕ \(run.stops) stopped", .stop) : TermSpan("nothing stopped", .mute))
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
        guard let landing = run.landing else {
            // An older box kept no landing record: what changed, and how to
            // take it back if it did land.
            let files = run.files
            guard files > 0 else { return [[TermSpan("Nothing landed", .fg, bold: true), TermSpan("  in \(place)", .mute)]] }
            return [[TermSpan(files == 1 ? "1 file changed" : "\(files) files changed", .fg, bold: true),
                     TermSpan("  for \(place)", .mute)],
                    [TermSpan("↶ ", .back), TermSpan("rv undo", .go), TermSpan(" takes back what landed", .mute)]]
        }
        guard landing.files > 0 else {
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
                return [TermSpan("○ ", .mute), agent, TermSpan(" didn't finish", .fg), place]
            }
            if run.endedOnError != nil {
                return [TermSpan("✕ ", .stop, bold: true), agent, TermSpan(" ended on an error", .fg), place]
            }
            return [TermSpan("✓ ", .ok, bold: true), agent, TermSpan(" finished", .fg), place]
        }
    }

    // MARK: - The timeline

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
