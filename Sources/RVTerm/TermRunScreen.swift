import Foundation
import RVDomain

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

    /// The steps: folded turns, then the open one with its lines.
    /// `inline` puts each turn's stops under it (no wall beside the steps).
    static func stepLines(_ run: TermRun, state: TermState, width: Int, inline: Bool = true) -> [[TermSpan]] {
        var out: [[TermSpan]] = []
        let filter = state.stopsOnly
        let earlier = run.earlierTurns
        if !earlier.isEmpty {
            // The box numbers turns across every run it held; this run
            // counts its own from 1, so the earlier ones fold unnumbered.
            let files = earlier.reduce(0) { $0 + $1.files }
            let which = earlier.count == 1 ? "1 turn" : "\(earlier.count) turns"
            out.append([TermSpan("▸ ", .ghost), TermSpan("↺ ", .mute), TermSpan(which, .mute),
                        TermSpan("  from earlier runs in this box · \(files == 1 ? "1 file" : "\(files) files")", .ghost)])
        }
        for (index, turn) in run.ownTurns.enumerated() {
            let start = max(run.began(turn), run.facts.started)
            let took = turn.ended.timeIntervalSince(start)
            let label = turn.kind == .start ? "start" : "turn \(index + 1)"
            let wall = wallSummary(run.lines(in: turn))
            // A turn that just ended: the shimmer crosses its name, then
            // it stays bright until it settles.
            var name = [TermSpan(label, .fg)]
            var rest: TermInk = .mute
            if case .lit(let elapsed) = state.reveal.phase(of: turn, runtime: run.facts.runtime, now: state.now) {
                name = elapsed < TermReveal.shimmer ? shimmer(label, elapsed: elapsed) : [TermSpan(label, .fg, bold: true)]
                rest = .soft
            }
            out.append(aligned([TermSpan("▸ ", .ghost), TermSpan("✓ ", .ok, bold: rest == .soft)] + name + [
                TermSpan("  " + turn.summary + (wall.isEmpty ? "" : " · " + wall), rest),
            ], right: [TermSpan("[\(duration(took))]", .mute)], width: width))
            for line in run.lines(in: turn) where inline && line.verdict != .ran {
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
                TermSpan("turn \(run.turnNumber)", .fg), TermSpan("  " + words, .mute),
            ], right: [TermSpan(duration(state.now.timeIntervalSince(since)), .mute)], width: width))
            for line in current where inline { out.append(wallLine(line, state: state, width: width)) }
        } else {
            // A finished run keeps what was stopped after its last turn.
            for line in current where inline && line.verdict != .ran { out.append(wallLine(line, state: state, width: width)) }
        }
        if out.isEmpty { out.append([TermSpan(inline ? "  Nothing left the box yet." : "  rv kept no steps for this run.", .mute)]) }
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
    static func wallLine(_ line: TermWallLine, state: TermState, width: Int, indent: Bool = true) -> [TermSpan] {
        var mark: TermSpan = switch line.verdict {
        case .ran: TermSpan("  ", .ghost)
        case .wouldStop: TermSpan("◐ ", .watch, bold: true)
        case .stopped: TermSpan("✕ ", .stop, bold: true)
        case .failed: TermSpan("✕ ", .stop)
        }
        var right: [TermSpan] = []
        var detail = line.detail ?? ""
        if line.count > 1 { detail += detail.isEmpty ? "×\(line.count)" : " · ×\(line.count)" }
        if !detail.isEmpty { right = [TermSpan(detail, .mute)] }
        // New: lit for a moment (bright, a › for a line that went
        // through), then a softer beat, then settled.
        var time: TermInk = .mute
        var kind: TermInk = .mute
        var bold = false
        if case .lit(let elapsed) = state.reveal.phase(of: line, now: state.now) {
            let strong = elapsed < TermReveal.lit * 0.6
            if strong, line.verdict == .ran { mark = TermSpan("› ", .ok, bold: true) }
            time = strong ? .fg : .soft
            kind = strong ? .soft : .mute
            bold = strong
        }
        let noteInk: TermInk = line.verdict == .stopped ? .stop : line.verdict == .wouldStop ? .watch : bold ? .soft : .mute
        var left = [TermSpan(indent ? "  " : ""), mark, TermSpan(TermScreen.clock(line.time, calendar: state.calendar, seconds: true), time),
                    TermSpan("  " + TermScreen.pad(line.kind.rawValue, 4) + "  ", kind),
                    TermSpan(line.subject, line.verdict == .stopped ? .stop : .fg, bold: bold)]
        if let note = line.note { left.append(TermSpan(" " + note, noteInk)) }
        return aligned(left, right: right, width: width)
    }

    static func footer(_ canvas: inout TermCanvas, _ state: TermState, _ run: TermRun, row: Int) {
        var keys: [(String, String)]
        if state.confirmingUndo != nil {
            let line: [TermSpan] = [TermSpan("Rewind the last turn?", .fg, bold: true),
                                    TermSpan(canvas.width >= 100 ? " Its files go back inside the box; r brings them again.   "
                                                                     : " Its files go back inside the box.   ", .mute),
                                    TermSpan("⏎", .soft, bold: true), TermSpan(" yes  ", .mute), TermSpan("esc", .soft, bold: true),
                                    TermSpan(" no", .mute)]
            canvas.segs(1, row, line, limit: canvas.width - 2)
            return
        } else if run.isRunning {
            keys = [("c", "changes"), ("u", "rewind last turn"), ("U", "rewind to a turn"), ("esc", "back")]
        } else if run.facts.stranded {
            keys = [("h", "land its files"), ("e", "reopen"), ("esc", "back")]
        } else {
            keys = [("e", "reopen in its box"), ("esc", "back")]
        }
        keys.insert(("ctrl-k", "everything"), at: keys.count - 1)
        // Narrow: ctrl-k goes first, then the keys just before esc.
        func used(_ keys: [(String, String)]) -> Int { keys.reduce(1) { $0 + $1.0.count + 1 + $1.1.count + 2 } }
        if used(keys) > canvas.width { keys.removeAll { $0.0 == "ctrl-k" } }
        while used(keys) > canvas.width, keys.count > 2 { keys.remove(at: keys.count - 2) }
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
        // Numbered and timed as `stepLines` does: this run's turns only.
        let earlier = run.earlierTurns.count
        if earlier > 0 {
            rows.append([TermSpan("↺ ", .mute), TermSpan("\(earlier == 1 ? "1 turn" : "\(earlier) turns") from earlier runs", .mute)])
        }
        for (index, turn) in run.ownTurns.enumerated() {
            let took = turn.ended.timeIntervalSince(max(run.began(turn), run.facts.started))
            rows.append(aligned([TermSpan("✓ ", .ok), TermSpan(turn.kind == .start ? "start  " : "\(index + 1)  ", .fg),
                                 TermSpan(turn.files == 1 ? "1 file" : "\(turn.files) files", .mute)],
                                right: [TermSpan("[\(duration(took))]", .mute)],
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

    /// A line from the box's edge in plain words, and the grey detail at
    /// its right: `reached api.anthropic.com` · `first time`, `asked for a
    /// key rv doesn't hold` · `refused`. Never a status code.
    static func edgeWords(_ line: TermWallLine) -> (text: String, detail: String) {
        let times = line.count > 1 ? "×\(line.count)" : ""
        let stopped = line.verdict == .stopped
        switch line.kind {
        case .key:
            if line.verdict == .failed { return ("sent " + (line.note ?? "a request rv couldn't read"), line.detail ?? "failed, not stopped") }
            if stopped {
                let site = line.note.map { " for \($0)" } ?? ""
                if line.subject == TermWall.unknownKey { return ("asked for a key rv doesn't hold" + site, line.detail ?? "refused") }
                return ("tried to use \(line.subject)" + site, line.detail ?? "stopped")
            }
            return ("used \(line.subject)" + (line.note.map { " " + $0 } ?? ""), times)
        case .net:
            if line.verdict == .failed {
                let host = line.subject.hasSuffix(":443") ? String(line.subject.dropLast(4)) : line.subject
                return ("\(line.note ?? "couldn't reach") \(host)", times.isEmpty ? "failed, not stopped" : "failed " + times)
            }
            if stopped { return ("tried to reach \(line.subject)", "stopped") }
            return ("reached \(line.subject)", line.verdict == .wouldStop ? "noted" : times.isEmpty ? "first time" : times)
        case .gh:
            return ("GitHub " + line.subject, stopped ? "stopped" : times)
        case .upload:
            return ("tried to upload to \(line.subject)", "stopped" + (line.detail.map { " · " + $0 } ?? ""))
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
        if seconds < 10 { return tenths(max(0, seconds)) + "s" }
        if whole < 60 { return "\(whole)s" }
        if whole < 3_600 { return "\(whole / 60)m " + (whole % 60).paddedDigits(width: 2) + "s" }
        return "\(whole / 3_600)h " + ((whole % 3_600) / 60).paddedDigits(width: 2) + "m"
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
        state.hostName.map { TermScreen.fit($0, 18) } ?? unnamedHost
    }

    #if os(macOS)
    private static let unnamedHost = "this Mac"
    #else
    private static let unnamedHost = "this computer"
    #endif
}

/// `%.1f`, as before. `String(format:)` is `@unsafe` in Darwin Foundation
/// (C varargs) and plain in swift-corelibs-foundation, so only Darwin marks it.
private func tenths(_ value: Double) -> String {
    #if canImport(Darwin)
    // unsafe: the format names exactly one Double, and one Double is passed.
    return unsafe String(format: "%.1f", value)
    #else
    return String(format: "%.1f", value)
    #endif
}
