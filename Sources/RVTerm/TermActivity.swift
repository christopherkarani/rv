import Foundation

/// Glance's bottom strip, as agreed in "rv term direction": a bar per
/// minute over the last 30 minutes (how many commands agents ran), the
/// marks of what happened above the minute they happened in, the same
/// window's counts on the right, and an axis under it.
///
///                     ◐               ✕       ↶
///     Last 30 minutes ▁ ▁ ▂ ▃ ▂ ▁ ▅ ▃ ▂ ▃ ▆ ▅ ▇    64 commands · ✕ 1 · ◐ 2 · ↶ 1
///                     04:08         04:23     now
///
/// Under `wideWidth` columns it is one line: a minute with a mark shows
/// the mark in place of its bar.
public enum TermActivity {
    /// Rows the strip takes at full width.
    public static let height = 3
    /// Narrower than this, the strip is one line.
    static let wideWidth = 100

    /// Rows the strip takes in a `width`-column window.
    public static func height(width: Int) -> Int { width < wideWidth ? 1 : height }
    /// How long a new row's dot and reason stay lit.
    public static let lit: TimeInterval = 2
    static let minutes = 30
    static let label = 17
    /// The bar heights, lowest first.
    static let bars = Array("▁▂▃▄▅▆▇")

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

    /// Box commands from the agents' own logs in the window, oldest first.
    static func boxCommands(_ state: TermState) -> [TermRow] {
        let window = TimeInterval(minutes * 60)
        return state.boxRows.filter {
            let age = state.now.timeIntervalSince($0.time)
            return age >= 0 && age < window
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
        let box = boxCommands(state)
        let counts = state.lastHalfHour
        let right = counts.spans(short: true)
        let wide = width - label - TermScreen.length(right) - 4 >= minutes * 2
        let cell = wide ? 2 : 1
        // One cell per minute, oldest left.
        var buckets = Array(repeating: (commands: 0, mark: nil as TermSpan?), count: minutes)
        func bucket(_ time: Date) -> Int? {
            let age = state.now.timeIntervalSince(time)
            guard age >= 0 else { return nil }
            return minutes - 1 - min(minutes - 1, Int(age / 60))
        }
        for row in box { if let index = bucket(row.time) { buckets[index].commands += 1 } }
        for row in window {
            guard let index = bucket(row.time) else { continue }
            if row.run == nil { buckets[index].commands += 1 }
            let lit = isLit(row, state.now)
            let mark: TermSpan? = switch row.event {
            case .ran: nil
            case .stopped: TermSpan("✕", .stop, bold: lit)
            case .wouldStop: row.copied ? TermSpan("↶", .back, bold: lit) : TermSpan("◐", .watch, bold: lit)
            }
            // A stop wins the minute, then ◐, then ↶.
            func rank(_ span: TermSpan?) -> Int { span?.text == "✕" ? 3 : span?.text == "◐" ? 2 : span == nil ? 0 : 1 }
            if rank(mark) > rank(buckets[index].mark) { buckets[index].mark = mark }
        }
        let most = max(1, buckets.map(\.commands).max() ?? 1)
        if canvas.width < wideWidth {
            // One line: the mark stands in for its minute's bar.
            let start = TermScreen.clock(state.now.addingTimeInterval(-Double(minutes * 60)), calendar: state.calendar, seconds: false)
            var pulse = [TermSpan(TermScreen.pad("Last 30 minutes", label), .mute), TermSpan(start + " ", .ghost)]
            for (index, bucket) in buckets.enumerated() {
                if let mark = bucket.mark {
                    pulse.append(mark)
                } else if bucket.commands == 0 {
                    pulse.append(TermSpan("·", .ghost))
                } else {
                    let level = min(bars.count - 1, (bucket.commands * (bars.count - 1) + most - 1) / most)
                    pulse.append(TermSpan(String(bars[level]), index >= minutes - 3 ? .soft : .mute))
                }
            }
            pulse.append(TermSpan(" now", .ghost))
            canvas.segs(3, y, TermRunScreen.aligned(pulse, right: right, width: width), limit: width)
            return
        }
        var marks = [TermSpan(String(repeating: " ", count: label))]
        var pulse = [TermSpan(TermScreen.pad("Last 30 minutes", label), .mute)]
        for (index, bucket) in buckets.enumerated() {
            let gap = cell == 2 && index < minutes - 1 ? " " : ""
            marks.append(bucket.mark.map { TermSpan($0.text + gap, $0.ink, bold: $0.bold) } ?? TermSpan(" " + gap))
            if bucket.commands == 0 {
                pulse.append(TermSpan("·" + gap, .ghost))
            } else {
                let level = min(bars.count - 1, (bucket.commands * (bars.count - 1) + most - 1) / most)
                // The newest minutes read a shade brighter.
                pulse.append(TermSpan(String(bars[level]) + gap, index >= minutes - 3 ? .soft : .mute))
            }
        }
        canvas.segs(3, y, marks, limit: width)
        let line = TermRunScreen.aligned(pulse, right: right, width: width)
        canvas.segs(3, y + 1, line, limit: width)

        // The axis under the bars: start, middle, now.
        let span = minutes * cell - (cell - 1)
        let start = TermScreen.clock(state.now.addingTimeInterval(-Double(minutes * 60)), calendar: state.calendar, seconds: false)
        let mid = TermScreen.clock(state.now.addingTimeInterval(-Double(minutes * 30)), calendar: state.calendar, seconds: false)
        var axis = Array(repeating: Character(" "), count: span)
        for (at, text) in [(0, start), (span / 2 - 2, mid), (span - 3, "now")] {
            for (offset, char) in text.enumerated() where at + offset < axis.count && at + offset >= 0 { axis[at + offset] = char }
        }
        canvas.put(3 + label, y + 2, String(axis), .ghost)
    }
}

/// A risky row's reason in rv's words: what the agent tried, not the
/// rule's id or the agent's shell.
public enum TermReasons {
    public static func words(for row: TermRow) -> String {
        if row.run != nil { return "at the edge of the box" }
        let rule = row.rule ?? ""
        let parts = rule.split(separator: ":", maxSplits: 1).map(String.init)
        var pattern = parts.last ?? rule
        // `rv.indeterminate/selfProtection`: the reason after the slash.
        if let slash = pattern.lastIndex(of: "/") { pattern = String(pattern[pattern.index(after: slash)...]) }
        switch pattern {
        case "selfProtection": return "changing rv itself"
        case "unresolvedInvocation": return "a command rv couldn't resolve"
        case "inlineProgramNeedsJudge": return "a program rv couldn't read"
        case "packageScriptUnresolved": return "a package script rv couldn't follow"
        case "budgetExhausted": return "rv ran out of time checking it"
        case "commandTooLarge": return "a command too large to check"
        case "corePacksUnavailable": return "rv's rules didn't load"
        case "unanalyzable": return "a command rv couldn't see into"
        default: break
        }
        if pattern.contains("rv-config") || pattern.contains("rv-settings") { return "reading rv's own settings" }
        if pattern.contains("mcp") { return "changing an agent's MCP settings" }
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
        return plain(pattern)
    }

    /// The short words for `row` when rv has them, nil when they would
    /// only be its rule id spelled out.
    public static func known(for row: TermRow) -> String? {
        let words = words(for: row)
        let rule = row.rule ?? ""
        let id = String(rule.split(whereSeparator: { $0 == ":" || $0 == "/" }).last ?? "")
        return row.run == nil && !id.isEmpty && words == plain(id) ? nil : words
    }

    /// A rule id as words: `cloud-cli-delete` and `cloudCliDelete` both
    /// read "cloud cli delete", never as an id.
    static func plain(_ id: String) -> String {
        var out = ""
        for char in id {
            if char == "-" || char == "_" || char == "." {
                out.append(" ")
            } else if char.isUppercase, !out.isEmpty, out.last != " " {
                out.append(" ")
                out.append(contentsOf: char.lowercased())
            } else {
                out.append(contentsOf: char.lowercased())
            }
        }
        return out
    }
}
