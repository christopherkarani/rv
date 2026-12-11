import Foundation

/// Glance, as agreed in "rv term Glance, redesigned": one sentence, the
/// live run in the only box on screen, runs that never came home folded
/// under one grey heading (`h` brings one home), earlier runs as rows,
/// and at the bottom a two-row chart and the last stop. At
/// `splitWidth` columns or more the selected run's wall streams on the
/// right, so ⏎ is rarely needed.
enum TermGlance {
    /// Wide enough to put the selected run beside the list.
    static let splitWidth = 110
    /// The list's width when split.
    static let listWidth = 58
    /// Runs that never came home, listed at most.
    static let strandedShown = 5

    static func draw(_ canvas: inout TermCanvas, _ state: TermState, top: Int, room: Int) {
        let width = canvas.width
        let bottom = top + room
        var y = top + 1
        let sentence = TermScreen.sentence(state, width: width)
        canvas.segs(3, y, sentence.head, limit: width - 6)
        canvas.segs(3, y + 1, sentence.sub, limit: width - 6)
        y += 3
        let groups = state.glanceGroups
        if let ask = state.waiting.first, !groups.live.contains(where: { !$0.asks.isEmpty }) {
            TermScreen.needCard(&canvas, x: 3, y: y, width: min(74, width - 6), ask: ask, total: state.waiting.count,
                                now: state.now)
            y += 7
        }
        let footerRows = 5
        let listBottom = bottom - footerRows
        if groups.all.isEmpty {
            TermScreen.guardOfferCard(&canvas, state, y: &y, bottom: bottom)
        } else if width >= splitWidth {
            split(&canvas, state, groups, y: y, bottom: listBottom)
        } else {
            stacked(&canvas, state, groups, y: y, bottom: listBottom)
        }
        chart(&canvas, state, y: bottom - 4)
    }

    // MARK: - Wide: list on the left, the selected run on the right

    static func split(_ canvas: inout TermCanvas, _ state: TermState, _ groups: TermGlanceGroups, y top: Int, bottom: Int) {
        let width = canvas.width
        var y = top
        var index = 0
        func row(_ spans: [TermSpan]) {
            guard y < bottom else { return }
            let mark = index == state.glanceRunIndex ? TermSpan("› ", .fg, bold: true) : TermSpan("  ")
            canvas.segs(3, y, [mark] + spans, limit: listWidth - 4)
            y += 1
            index += 1
        }
        if !groups.live.isEmpty {
            canvas.put(3, y, "Live", .mute)
            y += 1
            for run in groups.live { row(liveRow(run, state: state, width: listWidth - 6)) }
            y += 1
        } else {
            index = 0
        }
        if !groups.stranded.isEmpty, y + 1 < bottom {
            canvas.segs(3, y, [TermSpan("Never came home", .mute), TermSpan("  \(groups.strandedTotal)", .mute)])
            y += 1
            for run in groups.stranded { row(pastRow(run, state: state, width: listWidth - 6)) }
            y += 1
        }
        if !groups.earlier.isEmpty, y + 1 < bottom {
            canvas.put(3, y, "Earlier", .mute)
            y += 1
            for run in groups.earlier { row(pastRow(run, state: state, width: listWidth - 6)) }
        }
        // The selected run, beside the list.
        let x = listWidth + 2
        let paneWidth = width - x - 3
        for rule in top..<bottom { canvas.put(listWidth, rule, "│", .hair) }
        guard let run = groups.all[safe: state.glanceRunIndex] ?? groups.all.first else { return }
        var lines: [[TermSpan]] = [TermRunScreen.aligned(
            [TermSpan("run \(run.id)", .fg, bold: true),
             TermSpan("  \(run.facts.agent) · \(TermRunScreen.home(run.facts.project)) · "
                 + (run.facts.stranded ? "never came home" : run.facts.wall), .mute)],
            right: run.isRunning ? [TermSpan("⏎", .soft, bold: true), TermSpan(" open", .ghost)]
                : [TermSpan("h", .soft, bold: true), TermSpan(" bring home", .ghost)],
            width: paneWidth), []]
        // Steps, then the run's wall filling the room under them (newest
        // last), then how its work comes home.
        let tail = paneTail(run, state: state)
        let tailRows = tail.isEmpty ? 0 : tail.count + 1
        let steps = TermRunScreen.stepLines(run, state: state, width: paneWidth, inline: false)
        lines += steps.suffix(max(1, min(steps.count, (bottom - top - lines.count - tailRows) / 2)))
        let wall = TermRunScreen.wallLines(run, state: state)
        let wallRoom = bottom - top - lines.count - tailRows - 2
        if wallRoom >= 1 {
            lines += [[], TermRunScreen.wallHeader(run, state: state, width: paneWidth)]
            lines += wall.isEmpty ? [[TermSpan("Nothing crossed the box wall yet.", .mute)]]
                : wall.suffix(wallRoom).map { TermRunScreen.wallLine($0, state: state, width: paneWidth, indent: false) }
        }
        if !tail.isEmpty { lines += [[]] + tail }
        for (offset, line) in lines.enumerated() where top + offset < bottom {
            canvas.segs(x, top + offset, line, limit: paneWidth)
        }
    }

    /// Under the selected run's steps: what it is doing now and how its
    /// work comes home.
    static func paneTail(_ run: TermRun, state: TermState) -> [[TermSpan]] {
        let home = [TermSpan("Home      ", .mute)]
        if run.isRunning {
            var lines: [[TermSpan]] = []
            if let names = run.facts.current?.names, !names.isEmpty {
                lines.append([TermSpan("Now       ", .mute), TermSpan("files so far  ", .mute),
                              TermSpan(names.prefix(3).map { ($0 as NSString).lastPathComponent }.joined(separator: "  "), .fg)])
            }
            lines.append(home + [TermSpan("rv box done", .go), TermSpan("  when it finishes", .mute)])
            return lines
        }
        guard run.facts.stranded else {
            return [home + [TermSpan("rv box done", .go), TermSpan("  in " + TermRunScreen.home(run.facts.project), .mute)]]
        }
        let ended = run.facts.ended.map { TermScreen.clock($0, calendar: state.calendar, seconds: false) } ?? "—"
        return [
            [TermSpan("The box stopped about \(ended) without coming home; its work may still wait inside it.", .mute)],
            [TermSpan("Bringing it home shows the review: keep or drop each file.", .mute)],
            [],
            home + [TermSpan("cd \(TermRunScreen.home(run.facts.project)) && rv box done", .go)],
        ]
    }

    // MARK: - Narrow: stacked

    static func stacked(_ canvas: inout TermCanvas, _ state: TermState, _ groups: TermGlanceGroups, y top: Int, bottom: Int) {
        let width = canvas.width
        var y = top
        let boxWidth = min(74, width - 6)
        for (index, run) in groups.live.enumerated() where y + 5 <= bottom {
            liveBox(&canvas, run, state: state, x: 3, y: y, width: boxWidth,
                    selected: index == state.glanceRunIndex && groups.all.count > 1)
            y += 6
        }
        if !groups.stranded.isEmpty, y < bottom {
            let ids = groups.stranded.prefix(3).map { "\($0.id) \(TermScreen.ago($0.facts.started, state.now))" }
            let selected = groups.stranded.indices.contains(state.glanceRunIndex - groups.live.count)
            canvas.segs(3, y, TermRunScreen.aligned(
                [TermSpan(selected ? "› " : "", .fg, bold: true),
                 TermSpan("Never came home \(groups.strandedTotal)  ", .mute), TermSpan(ids.joined(separator: " · "), .mute)],
                right: [TermSpan("h", .soft, bold: true), TermSpan(" bring home", .ghost)], width: width - 6), limit: width - 6)
            y += 1
        }
        if !groups.earlier.isEmpty, y < bottom {
            var spans = [TermSpan("Earlier  ", .mute)]
            for (offset, run) in groups.earlier.enumerated() {
                if offset > 0 { spans.append(TermSpan(" · ", .ghost)) }
                spans.append(run.stops > 0
                    ? TermSpan("\(run.id) \(run.stops) stopped", .stop)
                    : TermSpan("\(run.id) \(run.facts.agent) \(TermRunScreen.home(run.facts.project))", .mute))
            }
            canvas.segs(3, y, spans, limit: width - 6)
        }
    }

    /// The live run's box at 80 columns: who, where, the turn; what
    /// crossed the wall last; the files so far.
    static func liveBox(_ canvas: inout TermCanvas, _ run: TermRun, state: TermState, x: Int, y: Int, width: Int, selected: Bool) {
        canvas.box(x, y, width, 5, selected ? .soft : .hair)
        let inner = width - 4
        canvas.segs(x + 2, y + 1, TermRunScreen.aligned(liveRow(run, state: state, width: nil),
                                                         right: [TermSpan(TermRunScreen.duration(run.duration(now: state.now)), .mute)],
                                                         width: inner), limit: inner)
        let files = run.facts.current?.files ?? 0
        var now: [TermSpan] = []
        if let last = run.lines.last {
            // "now" only while it is fresh; an older line says how old.
            let age = state.now.timeIntervalSince(last.time)
            now += [TermSpan(age < 180 ? "now  " : "last ", .mute), TermSpan(last.kind.rawValue + " ", .mute),
                    TermSpan(last.subject, .fg),
                    TermSpan(" · " + (age < 180 ? TermScreen.clock(last.time, calendar: state.calendar, seconds: false)
                        : TermScreen.ago(last.time, state.now)), .mute)]
        } else {
            now.append(TermSpan("now  nothing has crossed the box wall yet", .mute))
        }
        canvas.segs(x + 2, y + 2, TermRunScreen.aligned(
            now, right: files > 0 ? [TermSpan("\(files) \(files == 1 ? "file" : "files") so far", .mute)] : [], width: inner),
                    limit: inner)
        let names = (run.facts.current?.names ?? []).prefix(3).map { ($0 as NSString).lastPathComponent }
        canvas.segs(x + 2, y + 3, TermRunScreen.aligned([TermSpan("     " + names.joined(separator: "  "), .mute)],
                                                         right: [TermSpan("⏎", .soft, bold: true), TermSpan(" open", .ghost)],
                                                         width: inner), limit: inner)
    }

    // MARK: - Rows

    /// `⠋ claude  ~/rv_test   turn 3 · working   2m 50s`
    static func liveRow(_ run: TermRun, state: TermState, width: Int?) -> [TermSpan] {
        let mark: TermSpan = switch run.status {
        case .idle: TermSpan("○ ", .mute)
        case .needsYou: TermSpan("⏺ ", .agent, bold: true)
        default: TermSpan(TermRunScreen.spin(state.now) + " ", .watch)
        }
        let doing = switch run.status {
        case .idle: "waiting for you"
        case .needsYou: "needs you"
        case .working: "working"
        default: "running"
        }
        let left = [mark, TermSpan(run.facts.agent, .fg, bold: true),
                    TermSpan("  " + TermScreen.pad(TermScreen.fit(TermRunScreen.home(run.facts.project), 14), 14), .soft),
                    TermSpan("  turn \((run.facts.turns.last?.number ?? 0) + 1) · \(doing)", .mute)]
        guard let width else { return left }
        return TermRunScreen.aligned(left, right: [TermSpan(TermRunScreen.duration(run.duration(now: state.now)), .mute)],
                                     width: width)
    }

    /// `○ 0a3c9  claude  ~/rv_test   4 files · 1 key   2h`, all grey but a stop.
    static func pastRow(_ run: TermRun, state: TermState, width: Int) -> [TermSpan] {
        let left = [TermSpan(run.facts.stranded ? "○ " : "● ", .mute), TermSpan(run.id + "  ", .mute),
                    TermSpan(TermScreen.pad(run.facts.agent, 7) + " ", .mute),
                    TermSpan(TermScreen.pad(TermScreen.fit(TermRunScreen.home(run.facts.project), 12), 12) + "  ", .mute)]
        let what: [TermSpan] = run.stops > 0
            ? [TermSpan("\(run.stops) stopped", .stop)]
            : [TermSpan(run.totals.isEmpty ? "\(run.facts.turns.count) turns" : run.totals, .mute)]
        return TermRunScreen.aligned(left + what, right: [TermSpan(TermScreen.ago(run.facts.started, state.now), .mute)],
                                     width: width)
    }

    // MARK: - The chart and the last stop

    /// Two rows of bars, ✓ ran and ◐ would stop, over the last 30 minutes
    /// on a labelled axis, then the last stop (or the latest command on
    /// the Mac when nothing was stopped today).
    static func chart(_ canvas: inout TermCanvas, _ state: TermState, y: Int) {
        let width = canvas.width
        let barX = 17
        let bars = max(10, min(60, width - barX - 40))
        let window = TermTally.riverWindow
        var ran = Array(repeating: 0, count: bars)
        var risky = Array(repeating: 0, count: bars)
        var perMinute: [Int: Int] = [:]
        for row in state.rows where row.run == nil {
            let age = state.now.timeIntervalSince(row.time)
            guard age >= 0, age < window else { continue }
            let slot = bars - 1 - min(bars - 1, Int(age / window * Double(bars)))
            if row.event == .ran { ran[slot] += 1 } else { risky[slot] += 1 }
            perMinute[Int(row.time.timeIntervalSinceReferenceDate / 60), default: 0] += 1
        }
        let blocks = Array("▁▂▃▄▅▆▇█")
        func line(_ values: [Int]) -> String {
            let top = max(1, values.max() ?? 1)
            return String(values.map { $0 == 0 ? " " : blocks[min(blocks.count - 1, $0 * (blocks.count - 1) / top)] })
        }
        if ran.allSatisfy({ $0 == 0 }), risky.allSatisfy({ $0 == 0 }) {
            let quiet = state.rows.last(where: { $0.run == nil }).map { state.now.timeIntervalSince($0.time) } ?? window
            canvas.segs(3, y, [TermSpan(TermScreen.pad("✓ ran", barX - 3), .mute),
                               TermSpan(String(repeating: "▁", count: bars), .ghost),
                               TermSpan("  quiet for " + (quiet >= window ? "30 minutes" : TermRunScreen.duration(quiet)), .mute)])
        } else {
            // The busiest minute; on a tie, the latest.
            let peak = perMinute.max { ($0.value, $0.key) < ($1.value, $1.key) }
            let peakText = peak.map {
                "peak \(TermScreen.format($0.value))/min at "
                    + TermScreen.clock(Date(timeIntervalSinceReferenceDate: Double($0.key) * 60), calendar: state.calendar, seconds: false)
            } ?? ""
            canvas.segs(3, y, [TermSpan(TermScreen.pad("✓ ran", barX - 3), .mute), TermSpan(line(ran), .mute),
                               TermSpan("  \(TermScreen.format(ran.reduce(0, +))) in 30 min · " + peakText, .mute)])
            canvas.segs(3, y + 1, [TermSpan(TermScreen.pad("◐ would stop", barX - 3), .mute), TermSpan(line(risky), .watch),
                                   TermSpan("  \(TermScreen.format(risky.reduce(0, +))) in 30 min", .mute)])
            let start = TermScreen.clock(state.now.addingTimeInterval(-window), calendar: state.calendar, seconds: false)
            let mid = TermScreen.clock(state.now.addingTimeInterval(-window / 2), calendar: state.calendar, seconds: false)
            let end = TermScreen.clock(state.now, calendar: state.calendar, seconds: false)
            var axis = Array(repeating: Character(" "), count: bars + 5)
            for (at, text) in [(0, start), (bars / 2 - 2, mid), (bars - 5, end)] {
                for (offset, char) in text.enumerated() where at + offset < axis.count { axis[at + offset] = char }
            }
            canvas.put(barX, y + 2, String(axis), .ghost)
        }
        let today = state.calendar.startOfDay(for: state.now)
        if let stop = state.rows.last(where: { $0.event != .ran && $0.time >= today }) {
            // The command gives way so the line always ends with its ⏎ why.
            let head = [TermSpan(TermScreen.pad("Last stop", barX - 3), .mute), TermScreen.glyph(stop.event, ranMark: "✓"),
                        TermSpan(" " + TermScreen.clock(stop.time, calendar: state.calendar, seconds: false) + "  ", .mute)]
            let tail = [TermSpan(" · \(stop.agent)" + (stop.event == .stopped ? " · stopped" : " · would stop"), .mute),
                        TermSpan("   ⏎", .soft, bold: true), TermSpan(" why", .ghost)]
            let room = min(48, width - 6 - TermScreen.length(head) - TermScreen.length(tail))
            canvas.segs(3, y + 3, head + [TermSpan(TermScreen.fit(stop.display, max(8, room)), .fg)] + tail, limit: width - 6)
        } else if let latest = state.rows.last(where: { $0.run == nil }) {
            canvas.segs(3, y + 3, [
                TermSpan(TermScreen.pad("Latest", barX - 3), .mute), TermSpan("✓ ", .ok),
                TermSpan(TermScreen.fit(latest.display, max(20, width - 40)), .soft), TermSpan(" · \(latest.agent)", .mute),
            ], limit: width - 6)
        }
    }
}

/// Glance's runs, in the order ↑↓ moves through them.
public struct TermGlanceGroups: Equatable, Sendable {
    public var live: [TermRun]
    /// Runs that never came home, newest first, at most
    /// `TermGlance.strandedShown`.
    public var stranded: [TermRun]
    public var strandedTotal: Int
    /// Finished runs from the last week, newest first, at most three.
    public var earlier: [TermRun]

    public var all: [TermRun] { live + stranded + earlier }
}
