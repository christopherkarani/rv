import Foundation

/// A box run drawn like a deploy: a breadcrumb, a header of facts, turns as
/// steps (finished ones folded to one line, the one in progress open with
/// its wall lines), and the receipt once the agent has finished. Narrower
/// than `paneWidth`, it is the side pane: the run and nothing else.
public enum TermRunScreen {
    /// Narrower than this, rv term draws the side pane.
    public static let paneWidth = 60
    /// Narrower than this, even the pane does not fit.
    public static let paneMinimumWidth = 32
    /// The spinner's frames, one per tick.
    public static let spinner = Array("⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏")

    static func spin(_ now: Date) -> String {
        let frame = Int((now.timeIntervalSinceReferenceDate * 10).rounded(.down)) % spinner.count
        return String(spinner[max(0, frame)])
    }

    // MARK: - The page

    static func page(_ canvas: inout TermCanvas, _ state: TermState, _ run: TermRun, calendar: Calendar) {
        let width = canvas.width
        let height = canvas.height
        canvas.segs(1, 0, [
            TermSpan("◆ rv", .fg, bold: true), TermSpan(" / ", .ghost), TermSpan(host(state), .soft), TermSpan(" / ", .ghost),
            TermSpan("run \(run.id)", .fg, bold: true),
        ])
        canvas.segs(width - 10, 0, [TermSpan("esc", .soft, bold: true), TermSpan(" back", .ghost)])
        canvas.put(0, 1, String(repeating: "─", count: width), .hair)
        var y = 3
        let columns = [("Status", 14), ("Agent", 10), ("Project", 14), ("Box", 11), ("Duration", 10)]
        var x = 3
        for (label, size) in columns {
            canvas.put(x, y, label, .mute)
            x += size
        }
        x = 3
        let status = statusSpans(run, now: state.now)
        canvas.segs(x, y + 1, status, limit: 13)
        x += 14
        canvas.put(x, y + 1, TermScreen.fit(run.facts.agent, 9), .fg)
        x += 10
        canvas.put(x, y + 1, TermScreen.fit(home(run.facts.project), 13), .fg)
        x += 14
        canvas.put(x, y + 1, TermScreen.fit(run.facts.wall, 10), .fg)
        x += 11
        canvas.put(x, y + 1, duration(run.duration(now: state.now)), .fg)
        y += 3
        let right: [TermSpan] = run.isRunning
            ? [TermSpan("●", .ok), TermSpan(" live", .mute)]
            : [TermSpan("\(run.facts.turns.count) \(run.facts.turns.count == 1 ? "turn" : "turns")", .mute)]
        canvas.segs(3, y, [TermSpan("Turns", .fg, bold: true), TermSpan("  " + run.totals, .mute)], limit: width - 14)
        canvas.segs(width - 3 - TermScreen.length(right), y, right)
        y += 1
        let bottom = height - 2
        let tail = receiptLines(run, state: state)
        let room = bottom - y - (tail.isEmpty ? 0 : tail.count + 1)
        let steps = stepLines(run, state: state, width: width - 6)
        for line in steps.suffix(max(0, room)) {
            canvas.segs(3, y, line, limit: width - 4)
            y += 1
        }
        if !tail.isEmpty {
            y += 1
            for line in tail where y < bottom {
                canvas.segs(3, y, line, limit: width - 4)
                y += 1
            }
        }
        footer(&canvas, state, run, row: height - 1)
    }

    /// The steps: folded turns, then the open one with its lines.
    static func stepLines(_ run: TermRun, state: TermState, width: Int) -> [[TermSpan]] {
        var out: [[TermSpan]] = []
        let filter = state.wouldStopsOnly
        let earlier = run.earlierTurns
        if let first = earlier.first, let last = earlier.last {
            let files = earlier.reduce(0) { $0 + $1.files }
            let which = earlier.count == 1 ? "turn \(first.number)" : "turns \(first.number)–\(last.number)"
            out.append([TermSpan("▸ ", .ghost), TermSpan("· ", .ghost), TermSpan(which, .mute),
                        TermSpan("  from earlier runs in this box · \(files == 1 ? "1 file" : "\(files) files")", .ghost)])
        }
        for turn in run.ownTurns {
            let start = max(run.began(turn), run.facts.started)
            let took = turn.ended.timeIntervalSince(start)
            let label = turn.kind == .start ? "start" : "turn \(turn.number)"
            let wall = wallSummary(run.lines(in: turn))
            out.append(aligned([
                TermSpan("▸ ", .ghost), TermSpan("✓ ", .ok), TermSpan(label, .fg),
                TermSpan("  " + turn.summary + (wall.isEmpty ? "" : " · " + wall), .mute),
            ], right: [TermSpan("[\(duration(took))]", .mute)], width: width))
            for line in run.lines(in: turn) where line.verdict != .ran {
                out.append(wallLine(line, state: state, width: width))
            }
        }
        let current = run.currentLines.filter { !filter || $0.verdict != .ran }
        if run.isRunning {
            let now = run.facts.current
            let busy = run.status == .working || run.status == .running
            var words = run.status == .idle ? "waiting for your prompt" : "working"
            if let files = now?.files, files > 0 { words += " · \(files == 1 ? "1 file" : "\(files) files") so far" }
            // The guest's busy mark says when this turn began; otherwise
            // the last turn's end, never before the run.
            let since = (now?.state == .busy ? now?.since : nil)
                ?? max(run.facts.turns.last?.ended ?? run.facts.started, run.facts.started)
            out.append(aligned([
                TermSpan("▾ ", .ghost), busy ? TermSpan(spin(state.now) + " ", .watch) : TermSpan("○ ", .mute),
                TermSpan("turn \((run.facts.turns.last?.number ?? 0) + 1)", .fg), TermSpan("  " + words, .mute),
            ], right: [TermSpan(duration(state.now.timeIntervalSince(since)), .mute)], width: width))
            for line in current { out.append(wallLine(line, state: state, width: width)) }
            for ask in run.asks.prefix(2) {
                out.append([TermSpan("  ⏺ ", .agent, bold: true), TermSpan(TermScreen.clock(ask.since, calendar: state.calendar, seconds: true), .mute),
                            TermSpan("  " + TermScreen.fit(ask.summary, width - 24), .fg)])
                out.append([TermSpan("        "), TermSpan("a", .soft, bold: true), TermSpan(" allow  ", .mute),
                            TermSpan("d", .soft, bold: true), TermSpan(" deny", .mute)])
            }
        } else {
            // A finished run keeps what was stopped after its last turn.
            for line in current where line.verdict != .ran { out.append(wallLine(line, state: state, width: width)) }
        }
        if out.isEmpty { out.append([TermSpan("  Nothing crossed the box wall yet.", .mute)]) }
        return out
    }

    /// `2 sites · 1 key · gh ×3`: what crossed the wall in a folded turn.
    static func wallSummary(_ lines: [TermWallLine]) -> String {
        var parts: [String] = []
        let sites = Set(lines.filter { $0.kind == .net || $0.kind == .upload }.map(\.subject)).count
        let keys = Set(lines.filter { $0.kind == .key }.map(\.subject)).count
        let gh = lines.filter { $0.kind == .gh }.reduce(0) { $0 + $1.count }
        if sites > 0 { parts.append(sites == 1 ? "1 site" : "\(sites) sites") }
        if keys > 0 { parts.append(keys == 1 ? "1 key" : "\(keys) keys") }
        if gh > 0 { parts.append("gh ×\(gh)") }
        return parts.joined(separator: " · ")
    }

    /// `  ✕ 20:33:11  net   paste.rs · stopped        18 KB`
    static func wallLine(_ line: TermWallLine, state: TermState, width: Int) -> [TermSpan] {
        let mark: TermSpan = switch line.verdict {
        case .ran: TermSpan("  ", .ghost)
        case .wouldStop: TermSpan("◐ ", .watch, bold: true)
        case .stopped: TermSpan("✕ ", .stop, bold: true)
        }
        var right: [TermSpan] = []
        var detail = line.detail ?? ""
        if line.count > 1 { detail += detail.isEmpty ? "×\(line.count)" : " · ×\(line.count)" }
        if !detail.isEmpty { right = [TermSpan(detail, .mute)] }
        var left = [TermSpan("  "), mark, TermSpan(TermScreen.clock(line.time, calendar: state.calendar, seconds: true), .mute),
                    TermSpan("  " + TermScreen.pad(line.kind.rawValue, 4) + "  ", .mute), TermSpan(line.subject, .fg)]
        if let note = line.note { left.append(TermSpan(" " + note, .mute)) }
        return aligned(left, right: right, width: width)
    }

    /// The receipt once the agent finished: what changed, what was
    /// stopped, and the three commands.
    static func receiptLines(_ run: TermRun, state: TermState) -> [[TermSpan]] {
        guard !run.isRunning else {
            guard let message = state.message else { return [] }
            var lines = [[TermSpan(message.text, .fg)]]
            if let command = message.command { lines.append([TermSpan("> ", .mute), TermSpan(command, .go)]) }
            return lines
        }
        var counts: [TermSpan] = [TermSpan("✓ ", .ok), TermSpan("\(run.files == 1 ? "1 file" : "\(run.files) files") changed", .fg)]
        if run.stops > 0 { counts += [TermSpan("   ✕ ", .stop), TermSpan("\(run.stops) stopped", .fg)] }
        var tail: [String] = []
        if run.sites > 0 { tail.append(run.sites == 1 ? "1 site" : "\(run.sites) sites") }
        if run.keys > 0 { tail.append(run.keys == 1 ? "1 key" : "\(run.keys) keys") }
        if !tail.isEmpty { counts.append(TermSpan("   " + tail.joined(separator: " · "), .mute)) }
        return [
            [TermSpan("◆ \(run.facts.agent)", .fg, bold: true), TermSpan(" finished", .fg),
             TermSpan(" · \(duration(run.duration(now: state.now))) in the box", .mute)],
            counts,
            [],
            [TermSpan("Bring home:  ", .fg), TermSpan("rv box done", .go),
             TermSpan("   in \(home(run.facts.project))", .mute)],
        ]
    }

    static func footer(_ canvas: inout TermCanvas, _ state: TermState, _ run: TermRun, row: Int) {
        var keys: [(String, String)]
        if state.confirmingUndo != nil {
            let line: [TermSpan] = [TermSpan("Undo the newest turn?", .fg, bold: true),
                                    TermSpan(" Its files go back inside the box.   ", .mute),
                                    TermSpan("⏎", .soft, bold: true), TermSpan(" yes  ", .mute), TermSpan("esc", .soft, bold: true),
                                    TermSpan(" no", .mute)]
            canvas.segs(1, row, line, limit: canvas.width - 2)
            return
        } else if !run.asks.isEmpty {
            keys = [("a", "allow"), ("d", "deny"), ("esc", "back")]
        } else if run.isRunning {
            keys = [("u", "undo turn"), ("f", state.wouldStopsOnly ? "everything" : "stops only"), ("esc", "back")]
        } else {
            keys = [("h", "bring home"), ("esc", "back")]
        }
        var x = 1
        for (key, label) in keys {
            x = canvas.put(x, row, key, .soft, bold: true)
            x = canvas.put(x + 1, row, label, .ghost) + 2
        }
    }

    // MARK: - The side pane

    static func pane(_ canvas: inout TermCanvas, _ state: TermState, _ run: TermRun?, calendar: Calendar) {
        let width = canvas.width
        guard let run else {
            canvas.segs(1, 0, [TermSpan("◆ rv", .fg, bold: true), TermSpan("  no box running", .mute)])
            canvas.put(1, 2, TermScreen.fit(TermScreen.headline(state), width - 2), .fg, bold: true)
            return
        }
        let mark: TermSpan = run.isRunning ? TermSpan(spin(state.now) + " ", .watch) : TermSpan("● ", .ok)
        canvas.segs(1, 0, aligned([mark, TermSpan(run.facts.agent, .fg, bold: true), TermSpan(" · \(run.id)", .mute)],
                                  right: [TermSpan(duration(run.duration(now: state.now)), .mute)], width: width - 2))
        canvas.put(1, 1, TermScreen.fit(run.status.word.lowercased() + " · " + run.totals, width - 2), .mute)
        canvas.put(0, 2, String(repeating: "─", count: width), .hair)
        var rows: [[TermSpan]] = []
        for turn in run.facts.turns {
            rows.append(aligned([TermSpan("✓ ", .ok), TermSpan("\(turn.number)  ", .fg),
                                 TermSpan(turn.files == 1 ? "1 file" : "\(turn.files) files", .mute)],
                                right: [TermSpan("[\(duration(turn.ended.timeIntervalSince(run.began(turn))))]", .mute)],
                                width: width - 2))
        }
        for line in run.currentLines {
            let mark: TermSpan = line.verdict == .stopped ? TermSpan("✕ ", .stop) : line.verdict == .wouldStop
                ? TermSpan("◐ ", .watch) : TermSpan("  ")
            var text = line.subject
            if line.count > 1 { text += " ×\(line.count)" }
            rows.append([mark, TermSpan(TermScreen.clock(line.time, calendar: calendar, seconds: false) + "  ", .mute),
                         TermSpan(TermScreen.fit(text, width - 12), .fg)])
        }
        let room = canvas.height - 5
        var y = 3
        for row in rows.suffix(room) {
            canvas.segs(1, y, row, limit: width - 2)
            y += 1
        }
        if let message = state.message { canvas.put(1, canvas.height - 2, TermScreen.fit(message.text, width - 2), .fg) }
        footer(&canvas, state, run, row: canvas.height - 1)
    }

    // MARK: - Words

    static func statusSpans(_ run: TermRun, now: Date) -> [TermSpan] {
        switch run.status {
        case .working: [TermSpan("● ", .watch), TermSpan("Working", .fg, bold: true)]
        case .running: [TermSpan("● ", .watch), TermSpan("Running", .fg, bold: true)]
        case .idle: [TermSpan("○ ", .mute), TermSpan("Idle", .fg, bold: true)]
        case .needsYou: [TermSpan("⏺ ", .agent), TermSpan("Needs you", .fg, bold: true)]
        case .finished: [TermSpan("● ", .ok), TermSpan("Finished", .fg, bold: true)]
        }
    }

    /// Right-aligns `right` against `width`.
    static func aligned(_ left: [TermSpan], right: [TermSpan], width: Int) -> [TermSpan] {
        let gap = width - TermScreen.length(left) - TermScreen.length(right)
        guard gap >= 1 else { return left }
        return left + [TermSpan(String(repeating: " ", count: gap))] + right
    }

    /// `0.4s`, `48s`, `3m 02s`, `1h 05m`.
    public static func duration(_ seconds: TimeInterval) -> String {
        let whole = max(0, Int(seconds))
        if seconds < 10 { return String(format: "%.1fs", max(0, seconds)) }
        if whole < 60 { return "\(whole)s" }
        if whole < 3_600 { return "\(whole / 60)m " + String(format: "%02ds", whole % 60) }
        return "\(whole / 3_600)h " + String(format: "%02dm", (whole % 3_600) / 60)
    }

    /// `/Users/chris/code/app` as `~/code/app`.
    static func home(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        if parts.count >= 2, parts[0] == "Users" || parts[0] == "home" {
            return "~/" + parts.dropFirst(2).joined(separator: "/")
        }
        return path
    }

    static func host(_ state: TermState) -> String {
        state.hostName.map { TermScreen.fit($0, 18) } ?? "this Mac"
    }
}
