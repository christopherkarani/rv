import Foundation
import RVDomain

/// Draws a `TermState` at a size, as the v5c mock lays it out: tabs and
/// the mode in the top row, one view, and the keys that view takes on the
/// bottom row. Pure: the same state, size and calendar give the same
/// lines, which is what the tests and `rv term --once` read.
public enum TermScreen {
    /// Narrower or shorter than this, rv term draws a one-line note instead.
    public static let minimumWidth = 50
    public static let minimumHeight = 12

    public static func render(
        _ state: TermState, width: Int, height: Int, calendar: Calendar = .current
    ) -> [TermLine] {
        if width < TermRunScreen.paneWidth, width >= TermRunScreen.paneMinimumWidth, height >= minimumHeight {
            var canvas = TermCanvas(width: width, height: height)
            let run = state.shownRun ?? state.runs.first(where: \.isRunning) ?? state.runs.first
            TermRunScreen.pane(&canvas, state, run, calendar: calendar)
            return canvas.lines()
        }
        guard width >= minimumWidth, height >= minimumHeight else {
            var canvas = TermCanvas(width: width, height: height)
            canvas.segs(0, 0, [TermSpan("rv term needs at least \(minimumWidth)×\(minimumHeight).", .soft)], limit: width)
            return canvas.lines()
        }
        var canvas = TermCanvas(width: width, height: height)
        if state.changes != nil || state.rewind != nil {
            if let page = state.changes {
                TermChangesScreen.changes(&canvas, state, page)
            } else if let page = state.rewind {
                TermChangesScreen.rewind(&canvas, state, page, calendar: calendar)
            }
            if state.sheet == nil, state.changes?.confirming != true, let ask = state.waiting.first {
                askBar(&canvas, ask, waiting: state.waiting.count, row: height - 3)
            }
            if case .palette(let palette) = state.sheet {
                canvas.fadeAll()
                paletteSheet(&canvas, state, palette, bottom: height)
            }
            return canvas.lines()
        }
        if let run = state.shownRun {
            TermRunScreen.page(&canvas, state, run, calendar: calendar)
            if state.sheet == .keys {
                canvas.fadeAll()
                keysSheet(&canvas, state, bottom: height)
            } else if case .palette(let palette) = state.sheet {
                canvas.fadeAll()
                paletteSheet(&canvas, state, palette, bottom: height)
            }
            return canvas.lines()
        }
        topBar(&canvas, state, calendar: calendar)
        let top = 2
        let room = height - 4
        switch state.navigation.current {
        case .glance: glance(&canvas, state, top: top, room: room)
        case .stream: stream(&canvas, state, top: top, room: room, calendar: calendar)
        case .needsYou: needsYou(&canvas, state, top: top, room: room)
        }
        hints(&canvas, state, row: height - 1)
        if state.navigation.current == .stream, state.sheet == nil, state.confirmingClose == nil,
            let ask = state.waiting.first
        {
            askBar(&canvas, ask, waiting: state.waiting.count, row: height - 3)
        }
        if state.navigation.current == .needsYou, state.sheet == nil,
            let risk = state.recentRisk(within: TermState.toastWindow)
        {
            toast(&canvas, risk, bottom: height)
        }
        switch state.sheet {
        case nil: break
        case .keys:
            canvas.fadeAll()
            keysSheet(&canvas, state, bottom: height)
        case .why(let id):
            if let row = state.row(id: id) {
                canvas.fadeAll()
                whySheet(&canvas, row, bottom: height, calendar: calendar)
            }
        case .palette(let palette):
            canvas.fadeAll()
            paletteSheet(&canvas, state, palette, bottom: height)
        }
        return canvas.lines()
    }

    /// The Glance sentence: whether anything needs you.
    public static func headline(_ state: TermState) -> String {
        if let ask = state.waiting.first { return "\(ask.agent) is asking you something." }
        return "Nothing needs you."
    }

    // MARK: - Top and bottom rows

    static func topBar(_ canvas: inout TermCanvas, _ state: TermState, calendar: Calendar) {
        let width = canvas.width
        var x = canvas.segs(1, 0, [
            TermSpan("◆ rv", .fg, bold: true), TermSpan(" / ", .ghost), TermSpan(TermRunScreen.host(state), .soft),
        ]) + 5
        let asks = state.waiting.count
        var under: [(Int, Int)] = []
        for view in TermView.allCases {
            let on = state.navigation.current == view
            let label = view.title + (view == .needsYou && asks > 0 ? " \(asks)" : "")
            let end = canvas.put(x, 0, view.title, on ? .fg : .mute, bold: on)
            if view == .needsYou, asks > 0 { canvas.put(end + 1, 0, "\(asks)", .agent, bold: true) }
            if on { under.append((x, label.count)) }
            x += label.count + 4
        }
        canvas.put(0, 1, String(repeating: "─", count: width), .hair)
        for (start, count) in under { canvas.put(start, 1, String(repeating: "━", count: count), .fg) }
        // rv's health, not a mode: modes are on their way out.
        let pill: [TermSpan]
        if let until = state.pausedUntil, until > state.now {
            let minutes = max(1, Int((until.timeIntervalSince(state.now) + 59) / 60))
            pill = [TermSpan("◐", .watch), TermSpan(" paused · \(minutes) min", .soft)]
        } else {
            pill = [TermSpan("●", .ok), TermSpan(" rv on", .soft)]
        }
        let right = pill + [TermSpan("  " + clock(state.now, calendar: calendar, seconds: false), .mute)]
        canvas.segs(width - length(right) - 2, 0, right)
    }

    static func hints(_ canvas: inout TermCanvas, _ state: TermState, row: Int) {
        if let closing = state.confirmingClose {
            canvas.segs(1, row, [TermSpan("Close \(closing)?", .fg, bold: true),
                                 TermSpan(" Its box may still hold work (h brings it home). Closing only hides it.  ", .mute),
                                 TermSpan("⏎", .soft, bold: true), TermSpan(" close  ", .mute),
                                 TermSpan("esc", .soft, bold: true), TermSpan(" keep", .mute)], limit: canvas.width - 2)
            return
        }
        var keys: [(String, String)]
        let asking = !state.waiting.isEmpty
        switch state.navigation.current {
        case .glance:
            if asking {
                keys = [("a", "allow"), ("d", "deny"), ("3", "all requests")]
            } else if !state.glanceRuns.isEmpty {
                let picked = state.glanceRuns[safe: state.glanceRunIndex]
                keys = picked?.isRunning == false
                    ? [("e", "reopen"), ("h", "bring home"), ("x", "close"), ("⏎", "open run"), ("↑↓", "pick")]
                    : [("⏎", "open run"), ("↑↓", "pick"), ("space", "stream")]
            } else {
                keys = [("space", "stream"), ("3", "needs you")]
            }
        case .stream:
            keys = [("↑↓", "move"), ("⏎", "why"), ("f", state.wouldStopsOnly ? "everything" : "would-stops only"),
                    ("b", state.boxOnly ? "every agent" : "box only"), ("esc", "back")]
        case .needsYou:
            keys = asking ? [("a", "allow"), ("d", "deny"), ("esc", "back")] : [("esc", "back")]
        }
        keys.append(("ctrl-k", "everything"))
        keys.append(("?", "keys"))
        // Narrow: ctrl-k gives way first (? lists it), then the view's
        // own keys; ? stays.
        func used(_ keys: [(String, String)]) -> Int { keys.reduce(1) { $0 + $1.0.count + 1 + $1.1.count + 3 } }
        if used(keys) > canvas.width { keys.removeAll { $0.0 == "ctrl-k" } }
        while used(keys) > canvas.width, keys.count > 2 { keys.remove(at: keys.count - 2) }
        var x = 1
        for (key, label) in keys {
            x = canvas.put(x, row, key, .soft, bold: true)
            x = canvas.put(x + 1, row, label, .ghost) + 3
        }
    }

    // MARK: - Glance

    static func glance(_ canvas: inout TermCanvas, _ state: TermState, top: Int, room: Int) {
        TermGlance.draw(&canvas, state, top: top, room: room)
    }

    /// Glance's headline and the line under it.
    static func sentence(_ state: TermState, width: Int) -> (head: [TermSpan], sub: [TermSpan]) {
        let risk = state.recentRisk(within: TermState.recentRiskWindow)
        if let message = state.message, risk.map({ $0.time <= message.at }) ?? true {
            return ([TermSpan(message.text + ".", .fg, bold: true)], messageSub(message, width: width))
        }
        if let ask = state.waiting.first {
            let count = state.waiting.count
            return (
                [TermSpan("⏺ ", .agent, bold: true), TermSpan(ask.agent, .agent, bold: true),
                 TermSpan(" is asking you something.", .fg, bold: true)],
                [TermSpan("answer here, or press 3 to see " + (count > 1 ? "all \(count)" : "it") + " in Needs you", .mute)]
            )
        }
        if let risk {
            let head: [TermSpan] = risk.event == .stopped
                ? [TermSpan("✕ ", .stop, bold: true), TermSpan("rv stopped \(risk.agent).", .fg, bold: true)]
                : [TermSpan("◐ ", .watch, bold: true),
                   TermSpan("\(risk.agent) tried something risky. rv let it run and noted it.", .fg, bold: true)]
            return (head, [TermSpan(fit(risk.display, width - 24), .soft), TermSpan("   ⏎ why", .go)])
        }
        let outcome = state.mode == .guarding
            ? "\(format(state.tally.stoppedToday)) stopped"
            : "\(format(state.tally.watchedToday)) would have been stopped"
        var sub: [TermSpan]
        if let checked = state.checkedToday {
            sub = [TermSpan("\(format(checked)) \(checked == 1 ? "command" : "commands") checked today", .mute),
                   TermSpan("  ·  ", .ghost), TermSpan(outcome, .mute)]
        } else {
            sub = [TermSpan(outcome + " today", .mute)]
        }
        let groups = state.glanceGroups
        let running = groups.live
        if let first = running.first {
            let busy = running.contains { $0.status == .working || $0.status == .running }
            let doing = busy ? TermRunScreen.doing(first).map { fit($0, max(12, width - 40)) } ?? "working" : "waiting for you"
            let head = running.count == 1
                ? "\(first.facts.agent) is \(doing) in \(TermRunScreen.home(first.facts.project))."
                : "\(running.count) agents are \(busy ? "working" : "waiting") in boxes."
            return ([TermSpan(head, .fg, bold: true)], [TermSpan("Nothing needs you.  ", .mute)] + sub)
        }
        if !groups.all.isEmpty {
            return ([TermSpan("Nothing is running.", .fg, bold: true)], [TermSpan("Nothing needs you.  ", .mute)] + sub)
        }
        return ([TermSpan("Nothing needs you.", .fg, bold: true)], sub)
    }

    /// The line under a message: the command to type, or "back to work".
    static func messageSub(_ message: TermMessage, width: Int) -> [TermSpan] {
        guard let command = message.command else { return [TermSpan("back to work", .mute)] }
        return [TermSpan("→ ", .go, bold: true), TermSpan(fit(command, width - 8), .fg, bold: true)]
    }

    // MARK: - Stream

    static func stream(_ canvas: inout TermCanvas, _ state: TermState, top: Int, room: Int, calendar: Calendar) {
        let width = canvas.width
        let agentsWidth = width >= TermState.agentsColumnWidth ? 22 : 0
        let inspectorWidth = width >= TermState.inspectorWidth ? 38 : 0
        let x = 2 + (agentsWidth > 0 ? agentsWidth + 3 : 0)
        let span = width - x - 2 - (inspectorWidth > 0 ? inspectorWidth + 2 : 0)
        let focusOnAgents = agentsWidth > 0 && state.streamFocus == .agents
        if agentsWidth > 0 {
            canvas.put(2, top, "Agents", focusOnAgents ? .fg : .mute, bold: focusOnAgents)
            var y = top + 2
            let items: [(name: String?, label: String, sub: String, ink: TermInk)] =
                [(nil, "All agents", "\(state.agentsWorking) working", .fg)]
                + state.agents.map { ($0.name, $0.name, $0.project ?? "", .agent) }
            for item in items where y + 1 < top + room {
                let on = state.agentFilter == item.name
                let fill: TermFill? = on ? (focusOnAgents ? .sel : .panel) : nil
                if on { canvas.fill(1, y, agentsWidth + 1, 2, fill) }
                canvas.put(3, y, fit(item.label, agentsWidth - 3), on ? .fg : item.ink, bold: true)
                canvas.put(3, y + 1, fit(item.sub, agentsWidth - 3), .mute)
                y += 3
            }
        }
        let title = state.agentFilter ?? "All agents"
        canvas.segs(x, top, [
            TermSpan(title, state.agentFilter == nil ? .fg : .agent, bold: true), TermSpan("  live ", .mute), TermSpan("●", .ok),
        ])
        let chips = [("everything", !state.wouldStopsOnly && !state.boxOnly), ("◐ would stop", state.wouldStopsOnly),
                     ("box", state.boxOnly)]
        var chipX = x + span - chips.reduce(0) { $0 + $1.0.count + 3 } + 1
        for (label, on) in chips {
            let chip = " " + label + " "
            canvas.put(chipX, top, chip, on ? .fg : .ghost, bold: on, fill: on ? .sel : nil)
            chipX += chip.count + 1
        }
        let list = state.streamRows
        guard !list.isEmpty else {
            canvas.put(x, top + 2, state.wouldStopsOnly ? "Nothing would have been stopped in this list." : "No commands yet.", .mute)
            if state.checkedToday == nil {
                canvas.put(x, top + 3, fit("This rvd keeps no decision log yet, so only would-stops and stops show here.", span), .ghost)
            }
            return
        }
        let selected = state.selectedIndex
        let hasBox = list.contains { $0.run != nil }
        let visible = room - 2
        let start = max(0, selected - visible + 3)
        for offset in 0..<visible where start + offset < list.count {
            let row = list[start + offset]
            let y = top + 2 + offset
            if start + offset == selected {
                canvas.fill(x - 1, y, span + 2, 1, focusOnAgents ? .panel : .sel)
            }
            var column = canvas.put(x, y, clock(row.time, calendar: calendar, seconds: false), .ghost) + 2
            let mark = boxMark(row) ?? glyph(row.event, ranMark: "·")
            column = canvas.put(column, y, mark.text, mark.ink, bold: row.event != .ran || row.failed) + 2
            if state.agentFilter == nil {
                column = canvas.put(column, y, pad(fit(row.agent, 9), 9), .agent)
            }
            if hasBox { column = canvas.put(column, y, row.run == nil ? "     " : "box  ", .ghost) }
            let ran = row.event == .ran
            let failed = row.exitCode.map { "  exit \($0)" } ?? ""
            let text = fit(row.display, max(4, x + span - column - (row.failed ? failed.count : 0)))
            column = canvas.put(column, y, text, row.isLogged ? (ran ? .soft : .fg) : .mute, bold: !ran && row.isLogged)
            if row.failed { canvas.put(column, y, failed, .stop) }
        }
        if inspectorWidth > 0, let row = list[safe: selected] {
            inspector(&canvas, row, x: width - inspectorWidth - 1, y: top - 1, width: inspectorWidth + 1, height: room + 2,
                      closable: false, calendar: calendar)
        }
    }

    /// A box command's own mark: `✓` when it exited 0, a red `✕` when it
    /// failed, `·` while it runs. Nil for a command rv checked.
    static func boxMark(_ row: TermRow) -> TermSpan? {
        guard row.fromBox else { return nil }
        guard let code = row.exitCode else { return TermSpan("·", .ghost) }
        return code == 0 ? TermSpan("✓", .ok) : TermSpan("✕", .stop)
    }

    /// Why one row ran or stopped: the side panel on a wide Stream, and
    /// the `⏎` sheet on a narrow one.
    static func inspector(
        _ canvas: inout TermCanvas, _ row: TermRow, x: Int, y: Int, width: Int, height: Int, closable: Bool, calendar: Calendar
    ) {
        canvas.fill(x, y, width, height, .panel)
        let inner = width - 4
        let left = x + 2
        var line = y + 1
        let head: TermSpan
        switch row.event {
        case .stopped: head = TermSpan("✕  Stopped", .stop, bold: true)
        case .wouldStop: head = TermSpan("◐  Would stop", .watch, bold: true)
        case .ran where row.failed: head = TermSpan("✕  Failed in the box", .stop, bold: true)
        case .ran where row.fromBox: head = TermSpan(row.exitCode == nil ? "·  Running in the box" : "✓  Ran in the box",
                                                     row.exitCode == nil ? .mute : .ok, bold: true)
        case .ran: head = TermSpan("✓  Ran", .ok, bold: true)
        }
        canvas.segs(left, line, [head])
        canvas.put(left + inner - 8, line, clock(row.time, calendar: calendar, seconds: true), .ghost)
        line += 2
        canvas.segs(left, line, [TermSpan(row.agent, .agent, bold: true), TermSpan(row.project.map { "  " + $0 } ?? "", .mute)], limit: inner)
        line += 1
        if row.isLogged {
            for text in wrap(row.text, inner).prefix(3) {
                canvas.put(left, line, text, .fg, bold: true)
                line += 1
            }
        } else {
            for text in wrap(TermRow.notLoggedReason, inner).prefix(3) {
                canvas.put(left, line, text, .mute)
                line += 1
            }
        }
        line += 1
        var facts: [(String, String)] = []
        switch row.event {
        case .ran where row.fromBox:
            if let code = row.exitCode { facts.append(("Exit code", "\(code)")) }
            if let cwd = row.cwd { facts.append(("Box", TermRunScreen.home(cwd))) }
            facts.append(("Why it ran", "inside the box, only the wall stops things"))
        case .ran:
            facts.append(("Why it ran", row.rule ?? "no rule matched"))
        case .wouldStop, .stopped:
            facts.append(("Why", row.rule ?? "a rule matched"))
            if let cwd = row.cwd { facts.append(("Where", cwd)) }
            if row.event == .wouldStop { facts.append(("Guarding would", "stop it and tell \(row.agent) why")) }
        }
        for (label, value) in facts {
            guard line < y + height - 3 else { break }
            canvas.put(left, line, label, .ghost)
            line += 1
            for text in wrap(value, inner).prefix(2) {
                canvas.put(left, line, text, .soft)
                line += 1
            }
            line += 1
        }
        if closable {
            canvas.segs(left, y + height - 2, [TermSpan("esc", .go, bold: true), TermSpan(" close", .mute)], limit: inner)
        }
    }

    // MARK: - Needs you

    static func needsYou(_ canvas: inout TermCanvas, _ state: TermState, top: Int, room: Int) {
        let width = canvas.width
        let center = width / 2
        let cardWidth = min(72, width - 6)
        let cardHeight = 7
        let x = (width - cardWidth) / 2
        let y = top + max(2, (room - cardHeight) / 2)
        if let message = state.message {
            let line = max(top, y - 4)
            canvas.center(center, line, [TermSpan(message.text, .soft)])
            if message.command != nil { canvas.center(center, line + 1, messageSub(message, width: width)) }
        }
        let asks = state.waiting
        guard let first = asks.first else {
            canvas.center(center, y + 1, [TermSpan("✓  ", .ok, bold: true), TermSpan("Nothing needs you.", .fg, bold: true)])
            canvas.center(center, y + 3, [TermSpan("Agents keep working while they wait.", .mute)])
            return
        }
        if asks.count > 1 {
            for k in stride(from: min(2, asks.count - 1), through: 1, by: -1) {
                canvas.put(x + k * 3, y - k, "╭" + String(repeating: "─", count: max(0, cardWidth - 2 - k * 6)) + "╮", .hair)
            }
        }
        needCard(&canvas, x: x, y: y, width: cardWidth, ask: first, total: asks.count, now: state.now)
    }

    static func needCard(_ canvas: inout TermCanvas, x: Int, y: Int, width: Int, ask: TermAsk, total: Int, now: Date) {
        let ink: TermInk = ask.kind == "MCP tool" ? .go : .agent
        canvas.box(x, y, width, 7, ink, fill: .panel)
        let inner = width - 6
        let left = x + 3
        canvas.segs(left, y + 1, [TermSpan(ask.kind.uppercased(), .ghost), TermSpan(total > 1 ? "   1 of \(total)" : "", .ghost)])
        canvas.segs(left, y + 2, [
            TermSpan("⏺ ", ink), TermSpan(ask.agent, ink, bold: true),
            TermSpan(" " + fit(ask.summary, inner - ask.agent.count - 3), .fg, bold: true),
        ])
        let detail = [ask.detail, "asked " + ago(ask.since, now)].compactMap { $0 }.joined(separator: " · ")
        canvas.put(left, y + 3, fit(detail, inner), .mute)
        canvas.segs(left, y + 5, [
            TermSpan("a", .go, bold: true), TermSpan("  " + ask.allowLabel, .fg), TermSpan("      ", .ghost),
            TermSpan("d", .go, bold: true), TermSpan("  Deny", .fg),
        ], limit: inner)
        if let check = ask.check, check.count < inner - ask.allowLabel.count - 18 {
            canvas.put(left + inner - check.count, y + 5, check, .ghost)
        }
    }

    // MARK: - Over the view

    static func toast(_ canvas: inout TermCanvas, _ row: TermRow, bottom: Int) {
        let width = min(46, canvas.width - 4)
        let x = canvas.width - width - 2
        let y = bottom - 1 - 4
        let ink: TermInk = row.event == .stopped ? .stop : .watch
        canvas.box(x, y, width, 4, ink, fill: .panel)
        canvas.segs(x + 2, y + 1, [
            TermSpan(row.event == .stopped ? "✕ Stopped" : "◐ Would stop", ink, bold: true), TermSpan(" · " + row.agent, .agent),
        ], limit: width - 4)
        canvas.segs(x + 2, y + 2, [TermSpan(fit(row.display, width - 14), .fg), TermSpan("   space why", .go)], limit: width - 4)
    }

    static func keyRows(_ state: TermState) -> [(String, String)] {
        keyRows
    }

    static let keyRows: [(String, String)] = [
        ("1  2  3", "Glance, Stream, Needs you"),
        ("space", "glance ⇄ stream"),
        ("a  d", "allow, deny the request"),
        ("↑↓  ⏎", "move, why"),
        ("f", "would-stops only"),
        ("w", "why the latest risky command"),
        ("b", "box runs only"),
        ("h  u", "bring a run home, undo a turn"),
        ("e", "reopen a finished run"),
        ("n", "start a new agent in a box"),
        ("ctrl-k", "every action, by name"),
        ("x", "close a run that has stopped"),
        ("esc", "back"),
        ("q", "quit"),
    ]

    /// Stream's bottom bar while a request waits: answer it without
    /// leaving the rows.
    static func askBar(_ canvas: inout TermCanvas, _ ask: TermAsk, waiting: Int, row: Int) {
        let width = canvas.width
        canvas.fill(0, row - 1, width, 2, nil)
        canvas.put(0, row - 1, String(repeating: "─", count: width), .hair)
        var head: [TermSpan] = [TermSpan(" ⏺ ", .agent, bold: true), TermSpan("\(ask.agent) ", .fg, bold: true),
                                TermSpan(ask.summary, .fg)]
        if let detail = ask.detail { head.append(TermSpan("  \(detail)", .mute)) }
        if waiting > 1 { head.append(TermSpan("  · \(waiting - 1) more", .mute)) }
        let answer: [TermSpan] = [TermSpan("a", .soft, bold: true), TermSpan(" allow   ", .ghost),
                                  TermSpan("d", .soft, bold: true), TermSpan(" deny ", .ghost)]
        canvas.segs(1, row, head, limit: width - length(answer) - 4)
        canvas.segs(width - length(answer) - 1, row, answer)
    }

    /// `ctrl-k`: the palette, over the faded screen.
    static func paletteSheet(_ canvas: inout TermCanvas, _ state: TermState, _ palette: TermPaletteState, bottom: Int) {
        let shown = TermPalette.shown(state, palette)
        let width = min(68, canvas.width - 4)
        let rows = max(1, min(TermPalette.shownLimit, shown.count, bottom - 9))
        let height = rows + 4
        let x = max(1, (canvas.width - width) / 2)
        let y = max(1, min(3, bottom - height - 1))
        canvas.box(x, y, width, height, fill: .panel)
        canvas.put(x + 2, y, " everything ", .mute, fill: .panel)
        let cursor = Int(state.now.timeIntervalSinceReferenceDate * 2) % 2 == 0 ? "▌" : " "
        canvas.segs(x + 2, y + 1, [TermSpan("› ", .go, bold: true), TermSpan(palette.query, .fg), TermSpan(cursor, .soft)],
                    limit: width - 4)
        canvas.put(x + 1, y + 2, String(repeating: "─", count: width - 2), .hair, fill: .panel)
        if shown.isEmpty {
            canvas.put(x + 3, y + 3, "Nothing matches. Backspace to widen.", .mute, fill: .panel)
            return
        }
        let first = max(0, min(palette.selection - rows + 1, shown.count - rows))
        for (offset, item) in shown.dropFirst(first).prefix(rows).enumerated() {
            let line = y + 3 + offset
            let on = first + offset == palette.selection
            let fill: TermFill = on ? .sel : .panel
            canvas.fill(x + 1, line, width - 2, 1, fill)
            canvas.put(x + 2, line, on ? "›" : " ", .go, bold: true, fill: fill)
            canvas.put(x + 4, line, item.key, .go, bold: true, fill: fill)
            let detail = item.detail ?? ""
            let room = width - 13 - (detail.isEmpty ? 0 : detail.count + 2)
            canvas.put(x + 11, line, fit(item.title, max(4, room)), on ? .fg : .soft, bold: on, fill: fill)
            if !detail.isEmpty { canvas.put(x + width - 2 - detail.count, line, detail, .mute, fill: fill) }
        }
        canvas.segs(x + 2, y + height - 1, [TermSpan(" ↑↓ ", .soft, bold: true), TermSpan("pick ", .mute),
                                            TermSpan(" ⏎ ", .soft, bold: true), TermSpan("do it ", .mute),
                                            TermSpan(" esc ", .soft, bold: true), TermSpan("close ", .mute)])
    }

    static func keysSheet(_ canvas: inout TermCanvas, _ state: TermState, bottom: Int) {
        let keyRows = keyRows(state)
        let width = min(50, canvas.width - 4)
        let height = keyRows.count + 4
        let x = max(1, (canvas.width - width) / 2)
        let y = max(1, (bottom - height) / 2)
        canvas.box(x, y, width, height, fill: .panel)
        canvas.put(x + 3, y + 1, "Keys", .fg, bold: true)
        for (index, row) in keyRows.enumerated() {
            canvas.put(x + 3, y + 3 + index, pad(row.0, 9), .go, bold: true)
            canvas.put(x + 13, y + 3 + index, row.1, .soft)
        }
    }

    static func whySheet(_ canvas: inout TermCanvas, _ row: TermRow, bottom: Int, calendar: Calendar) {
        let width = min(64, canvas.width - 4)
        let height = bottom - 4
        let x = max(1, (canvas.width - width) / 2)
        let y = max(1, (bottom - height) / 2)
        let ink: TermInk
        switch row.event {
        case .ran: ink = .hair
        case .wouldStop: ink = .watch
        case .stopped: ink = .stop
        }
        canvas.box(x, y, width, height, ink, fill: .panel)
        inspector(&canvas, row, x: x + 1, y: y + 1, width: width - 2, height: height - 2, closable: true, calendar: calendar)
    }

    // MARK: - Pieces

    static func glyph(_ event: TermEvent, ranMark: String) -> TermSpan {
        switch event {
        case .ran: TermSpan(ranMark, .ghost)
        case .wouldStop: TermSpan("◐", .watch, bold: true)
        case .stopped: TermSpan("✕", .stop, bold: true)
        }
    }

    static func ago(_ time: Date, _ now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(time)))
        switch seconds {
        case ..<60: return "\(seconds)s ago"
        case ..<3600: return "\(seconds / 60)m ago"
        case ..<86_400: return "\(seconds / 3600)h ago"
        default: return "\(seconds / 86_400)d ago"
        }
    }

    static func clock(_ time: Date, calendar: Calendar, seconds: Bool) -> String {
        let parts = calendar.dateComponents([.hour, .minute, .second], from: time)
        let hm = (parts.hour ?? 0).paddedDigits(width: 2) + ":" + (parts.minute ?? 0).paddedDigits(width: 2)
        return seconds ? hm + ":" + (parts.second ?? 0).paddedDigits(width: 2) : hm
    }

    /// 1284 as "1,284".
    static func format(_ number: Int) -> String {
        let digits = String(abs(number))
        var out = ""
        for (index, char) in digits.enumerated() {
            if index > 0, (digits.count - index) % 3 == 0 { out.append(",") }
            out.append(char)
        }
        return number < 0 ? "-" + out : out
    }

    static func length(_ spans: [TermSpan]) -> Int { spans.reduce(0) { $0 + $1.text.count } }

    /// `text` cut to `width` characters, ending in "…" when cut.
    static func fit(_ text: String, _ width: Int) -> String {
        guard width > 0 else { return "" }
        guard text.count > width else { return text }
        return String(text.prefix(max(0, width - 1))) + "…"
    }

    static func pad(_ text: String, _ width: Int) -> String {
        text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
    }

    /// Words onto lines of at most `width` characters; a word longer than
    /// a line is cut.
    static func wrap(_ text: String, _ width: Int) -> [String] {
        guard width > 0 else { return [] }
        var lines: [String] = []
        var line = ""
        for word in text.split(separator: " ", omittingEmptySubsequences: true) {
            let word = String(word)
            if line.isEmpty {
                line = fit(word, width)
            } else if line.count + 1 + word.count <= width {
                line += " " + word
            } else {
                lines.append(line)
                line = fit(word, width)
            }
        }
        if !line.isEmpty { lines.append(line) }
        return lines
    }
}
