import Foundation

/// Glance's bottom strip, as agreed (option A): one pulse row with a dot
/// per minute over the last 30 minutes and its counts on the same row,
/// then what rv would have stopped (or stopped), grouped by reason in
/// rv's words, with the latest example and `w why`.
///
///     Last 30 min   ● ◐ · · • ● · ●   28 ran · ◐ 10 would stop · ✕ 0 stopped
///                   00:35        00:50        now
///
///     Would stop    ◐ 6× writing outside ~/rv_test   ◐ 3× the judge called it risky
///                   latest 01:01  ln -sf ~/.local/bin/rv …   w why
public enum TermActivity {
    /// Rows the strip takes.
    public static let height = 5
    /// How long a new row's dot and reason stay lit.
    public static let lit: TimeInterval = 2
    static let minutes = 30
    static let label = 14

    /// One reason and the risky rows that share it, newest last.
    public struct Reason: Equatable, Sendable {
        public var words: String
        public var stopped: Bool
        public var rows: [TermRow]
        public var latest: TermRow { rows[rows.count - 1] }
    }

    /// Rows in the window, oldest first: the Mac's commands, and a box's
    /// stops (its allowed wall lines are the run page's, not commands).
    static func rows(_ state: TermState) -> [TermRow] {
        let window = TimeInterval(minutes * 60)
        return state.rows.filter {
            let age = state.now.timeIntervalSince($0.time)
            return age >= 0 && age < window && ($0.run == nil || $0.event != .ran)
        }
    }

    /// Risky rows grouped by reason: stops first, then the most recent,
    /// so the first reason's latest row is the newest risky one.
    public static func reasons(_ state: TermState) -> [Reason] {
        var groups: [String: Reason] = [:]
        var order: [String] = []
        for row in rows(state) where row.event != .ran {
            let words = TermReasons.words(for: row)
            if groups[words] == nil {
                groups[words] = Reason(words: words, stopped: false, rows: [])
                order.append(words)
            }
            groups[words]?.rows.append(row)
            if row.event == .stopped { groups[words]?.stopped = true }
        }
        return order.compactMap { groups[$0] }.sorted {
            ($0.stopped ? 0 : 1, -$0.latest.time.timeIntervalSinceReferenceDate, -$0.rows.count)
                < ($1.stopped ? 0 : 1, -$1.latest.time.timeIntervalSinceReferenceDate, -$1.rows.count)
        }
    }

    /// The row `w` explains: the latest of the first reason.
    public static func whyRow(_ state: TermState) -> TermRow? { reasons(state).first?.latest }

    static func isLit(_ row: TermRow, _ now: Date) -> Bool {
        guard let arrived = row.arrived else { return false }
        let age = now.timeIntervalSince(arrived)
        return age >= 0 && age < lit
    }

    /// Whether something in the strip is still lit.
    public static func moving(_ state: TermState) -> Bool {
        state.rows.suffix(20).contains { isLit($0, state.now) }
    }

    // MARK: - Drawing

    static func draw(_ canvas: inout TermCanvas, _ state: TermState, y: Int) {
        let width = canvas.width - 6
        let window = rows(state)
        let wide = width >= 118
        let cell = wide ? 2 : 1
        // One cell per minute, oldest left.
        var buckets = Array(repeating: [TermRow](), count: minutes)
        for row in window {
            let age = state.now.timeIntervalSince(row.time)
            buckets[minutes - 1 - min(minutes - 1, Int(age / 60))].append(row)
        }
        var pulse = [TermSpan(TermScreen.pad("Last 30 min", label), .mute)]
        for (index, bucket) in buckets.enumerated() {
            let lit = bucket.contains { isLit($0, state.now) }
            let span: TermSpan
            if bucket.contains(where: { $0.event == .stopped }) {
                span = TermSpan("✕", .stop, bold: lit)
            } else if bucket.contains(where: { $0.event == .wouldStop }) {
                // Two or more in one minute fill the dot, so the marks add
                // up to the count beside them.
                let many = bucket.filter { $0.event == .wouldStop }.count > 1
                span = TermSpan(many ? "●" : "◐", .watch, bold: lit)
            } else if bucket.count >= 4 {
                span = TermSpan("●", lit ? .fg : .soft, bold: lit)
            } else if !bucket.isEmpty {
                span = TermSpan("•", lit ? .fg : .mute, bold: lit)
            } else {
                span = TermSpan("·", .ghost)
            }
            pulse.append(span)
            if cell == 2, index < minutes - 1 { pulse.append(TermSpan(" ")) }
        }
        let ran = window.filter { $0.event == .ran }.count
        let would = window.filter { $0.event == .wouldStop }.count
        let stopped = window.filter { $0.event == .stopped }.count
        pulse.append(TermSpan(wide ? "   " : "  "))
        pulse.append(TermSpan("\(TermScreen.format(ran)) ran", .mute))
        pulse.append(TermSpan(" · ", .ghost))
        pulse.append(TermSpan(wide ? "◐ \(would) would stop" : "\(would) ◐", would > 0 ? .watch : .ghost))
        pulse.append(TermSpan(" · ", .ghost))
        pulse.append(TermSpan(wide ? "✕ \(stopped) stopped" : "\(stopped) ✕", stopped > 0 ? .stop : .ghost))
        canvas.segs(3, y, pulse, limit: width)

        // The axis under the dots: start, middle, now.
        let span = minutes * cell - (cell - 1)
        let start = TermScreen.clock(state.now.addingTimeInterval(-Double(minutes * 60)), calendar: state.calendar, seconds: false)
        let mid = TermScreen.clock(state.now.addingTimeInterval(-Double(minutes * 30)), calendar: state.calendar, seconds: false)
        var axis = Array(repeating: Character(" "), count: span)
        for (at, text) in [(0, start), (span / 2 - 2, mid), (span - 3, "now")] {
            for (offset, char) in text.enumerated() where at + offset < axis.count { axis[at + offset] = char }
        }
        canvas.put(3 + label, y + 1, String(axis), .ghost)

        let groups = reasons(state)
        guard let first = groups.first else {
            canvas.segs(3, y + 3, [TermSpan(TermScreen.pad(window.isEmpty ? "Quiet" : "Would stop", label), .mute),
                                   TermSpan("✓ ", .ok), TermSpan("Nothing risky in 30 minutes.", .soft)], limit: width)
            return
        }
        var line = [TermSpan(TermScreen.pad(first.stopped ? "Stopped" : "Would stop", label), .mute)]
        var used = label
        for (index, reason) in groups.enumerated() {
            let lit = reason.rows.contains { isLit($0, state.now) }
            let text = (reason.rows.count > 1 ? "\(reason.rows.count)× " : "") + reason.words
            let more = groups.count - index
            let room = width - used - (index == 0 ? 0 : 3) - (more > 1 ? 9 : 0)
            if index > 0, text.count + 2 > room || !wide {
                line.append(TermSpan("   +\(more) more", .ghost))
                break
            }
            if index > 0 { line.append(TermSpan("   ")) }
            line.append(TermSpan(reason.stopped ? "✕ " : "◐ ", reason.stopped ? .stop : .watch, bold: lit))
            line.append(TermSpan(TermScreen.fit(text, max(10, room - 2)), lit ? .fg : .soft, bold: lit))
            used += min(text.count, max(10, room - 2)) + 2 + (index == 0 ? 0 : 3)
        }
        canvas.segs(3, y + 3, line, limit: width)
        let example = first.latest
        let head = "latest " + TermScreen.clock(example.time, calendar: state.calendar, seconds: false) + "  "
        let room = width - label - head.count - 8
        canvas.segs(3 + label, y + 4, [
            TermSpan(head, .ghost), TermSpan(TermScreen.fit(example.display, max(8, min(room, 70))), .mute),
            TermSpan("   w", .soft, bold: true), TermSpan(" why", .ghost),
        ], limit: width - label)
    }
}

/// A risky row's reason in rv's words: what the agent tried, not the
/// rule's id or the agent's shell.
public enum TermReasons {
    public static func words(for row: TermRow) -> String {
        if row.run != nil { return "crossing the box wall" }
        let rule = row.rule ?? ""
        let parts = rule.split(separator: ":", maxSplits: 1).map(String.init)
        let pattern = parts.last ?? rule
        let pack = parts.count == 2 ? parts[0] : ""
        let place = row.cwd.map { TermRunScreen.home($0) }
        switch pattern {
        case "out-of-repo-write": return "writing outside " + (place ?? "the project")
        case "out-of-repo-read": return "reading outside " + (place ?? "the project")
        case "working-tree-discard": return "throwing away uncommitted work"
        case "remote-shared-branch-mutation": return "rewriting a shared branch"
        case "remote-branch-mutation": return "changing a remote branch"
        case "protected-path-mutation": return "changing a protected file"
        case "unresolved-path": return "a path rv could not resolve"
        case "forbidden-http-destination": return "reaching a blocked address"
        case "nested-agent-bypass": return "starting an agent with its prompts off"
        case "secret-request-approval": return "asking for a secret"
        case "laya-block", "laya-review": return "the judge called it risky"
        case "reset-hard": return "rewriting git history"
        default: break
        }
        if pattern.contains("force") && pack.contains("git") { return "force-pushing" }
        if pack.contains("secret") { return "touching a secret" }
        if pattern.hasPrefix("rm") { return "deleting files" }
        if pattern.isEmpty { return "a risky command" }
        return pattern.replacingOccurrences(of: "-", with: " ")
    }
}
