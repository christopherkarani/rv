import Foundation

/// Draws the changes page (`c`) and the rewind page (`U`): a list on the
/// left that pops in row by row, the picked row's detail on the right
/// (stacked below at 80 columns), and the keys on the bottom row.
enum TermChangesScreen {
    /// At this width or wider the list and the detail sit side by side.
    static let splitWidth = 100

    static func header(_ canvas: inout TermCanvas, _ state: TermState, run: String, page: String) {
        canvas.segs(1, 0, [TermSpan("◆ rv", .fg, bold: true), TermSpan(" / ", .ghost), TermSpan(TermRunScreen.host(state), .soft),
                           TermSpan(" / ", .ghost), TermSpan("run \(run)", .soft), TermSpan(" / ", .ghost),
                           TermSpan(page, .fg, bold: true)])
        canvas.segs(canvas.width - 10, 0, [TermSpan("esc", .soft, bold: true), TermSpan(" back", .ghost)])
        canvas.put(0, 1, String(repeating: "─", count: canvas.width), .hair)
    }

    static func keys(_ canvas: inout TermCanvas, _ keys: [(String, String)], row: Int) {
        var x = 1
        for (key, label) in keys {
            guard x + key.count + label.count + 1 < canvas.width else { break }
            x = canvas.put(x, row, key, .soft, bold: true)
            x = canvas.put(x + 1, row, label, .ghost) + 3
        }
    }

    /// The message line under the header: a question, a result, or nothing.
    static func note(_ canvas: inout TermCanvas, _ state: TermState, row: Int) {
        guard let message = state.message else { return }
        let ink: TermInk = message.text.hasPrefix("✓") ? .ok : message.text.hasPrefix("✕") ? .stop : .soft
        canvas.segs(3, row, [TermSpan(message.text, ink)], limit: canvas.width - 6)
    }

    static func counts(_ file: TermChangedFile) -> [TermSpan] {
        guard let added = file.added, let removed = file.removed else { return [TermSpan("binary", .mute)] }
        var spans: [TermSpan] = []
        if added > 0 { spans.append(TermSpan("+\(added)", .ok)) }
        if removed > 0 { spans += [TermSpan(added > 0 ? " " : ""), TermSpan("−\(removed)", .stop)] }
        return spans.isEmpty ? [TermSpan("mode", .mute)] : spans
    }

    static func fileRow(_ canvas: inout TermCanvas, _ file: TermChangedFile, x: Int, y: Int, width: Int, on: Bool,
                        pop: TermPop, mark: String = "›")
    {
        guard pop != .hidden else { return }
        if on { canvas.fill(x, y, width, 1, .sel) }
        canvas.put(x, y, on ? mark : " ", .go, bold: true)
        let right: [TermSpan] = file.takenBack ? [TermSpan("taken back", .mute)] : counts(file)
        let rightWidth = right.reduce(0) { $0 + $1.text.count }
        let name = TermScreen.fit(TermText.clean(file.name), max(4, width - rightWidth - 4))
        canvas.put(x + 2, y, name, file.takenBack ? .ghost : (pop == .lit || on ? .fg : .soft), bold: pop == .lit || on)
        canvas.segs(x + width - rightWidth - 1, y, right)
    }

    static func diffLine(_ canvas: inout TermCanvas, _ line: String, x: Int, y: Int, width: Int) {
        let ink: TermInk = line.hasPrefix("+") ? .ok : line.hasPrefix("-") ? .stop : line.hasPrefix("@@") ? .mute : .soft
        canvas.put(x, y, TermScreen.fit(line, width), ink)
    }

    /// Diff lines worth showing: the hunks, without git's file headers.
    /// Headers end at the first `@@`: past it, `--- x` is a deleted line
    /// `-- x`, and only a new `diff --git` starts headers again.
    static func shown(_ diff: [String]) -> [String] {
        var inHeader = true
        return diff.filter { line in
            if line.hasPrefix("diff --git") { inHeader = true }
            if line.hasPrefix("@@") { inHeader = false }
            guard inHeader else { return true }
            return !line.hasPrefix("diff --git") && !line.hasPrefix("index ") && !line.hasPrefix("--- ") && !line.hasPrefix("+++ ")
                && !line.hasPrefix("new file mode") && !line.hasPrefix("deleted file mode")
        }
    }

    // MARK: - Changes

    static func changes(_ canvas: inout TermCanvas, _ state: TermState, _ page: TermChanges) {
        let width = canvas.width, height = canvas.height
        header(&canvas, state, run: page.run, page: "changes")
        let spans = TermChanges.spans
        let index = spans.firstIndex(of: page.span) ?? 0
        var line: [TermSpan] = [TermSpan(index > 0 ? "‹ " : "  ", .soft)]
        if let previous = spans[safe: index - 1] { line.append(TermSpan(previous.label + "   ", .mute)) }
        line.append(TermSpan(page.span.label, .fg, bold: true))
        if let next = spans[safe: index + 1] { line.append(TermSpan("   " + next.label + " ›", .mute)) }
        canvas.segs(2, 3, line, limit: width - 26)
        if let files = page.files {
            let added = files.compactMap(\.added).reduce(0, +), removed = files.compactMap(\.removed).reduce(0, +)
            let summary = [TermSpan("\(page.total) file\(page.total == 1 ? "" : "s") · ", .mute), TermSpan("+\(added)", .ok),
                           TermSpan(" ", .mute), TermSpan("−\(removed)", .stop)]
            canvas.segs(width - TermScreen.length(summary) - 2, 3, summary)
        }
        if page.confirming, let file = page.picked, case .turn(let back) = page.span {
            canvas.segs(3, 5, [TermSpan("Put \(TermText.clean(file.name)) back to how it was before \(back == 1 ? "the newest turn" : "\(back) turns back")?", .fg, bold: true),
                               TermSpan("  y", .soft, bold: true), TermSpan(" yes  ", .mute), TermSpan("esc", .soft, bold: true),
                               TermSpan(" no", .mute)], limit: width - 6)
        } else {
            note(&canvas, state, row: 5)
        }
        let top = 7, bottom = height - 2
        guard let files = page.files else {
            canvas.put(3, top, "\(TermRunScreen.spin(state.now)) asking the box…", .mute)
            return keys(&canvas, [("esc", "back")], row: height - 1)
        }
        if let why = page.unavailable {
            canvas.put(3, top, TermScreen.fit(why, width - 6), .soft)
        } else if files.isEmpty {
            canvas.put(3, top, "Nothing changed \(page.span.label).", .soft)
        }
        let split = width >= splitWidth
        let listWidth = split ? min(44, width / 3) : width - 6
        let listRows = split ? bottom - top : min(files.count, max(3, (bottom - top) / 3))
        let first = max(0, min(page.selected - listRows + 1, files.count - listRows))
        for (offset, file) in files.dropFirst(first).prefix(listRows).enumerated() {
            let i = first + offset
            fileRow(&canvas, file, x: 3, y: top + offset, width: listWidth, on: i == page.selected,
                    pop: state.pop(i, arrived: page.arrived))
        }
        if page.total > files.count {
            canvas.put(3, top + min(listRows, files.count), "+ \(page.total - files.count) more not listed", .ghost)
        }
        let dx = split ? listWidth + 6 : 3
        let dy = split ? top : top + listRows + 1
        if split {
            for row in top..<bottom { canvas.put(listWidth + 4, row, "│", .hair) }
        } else if !files.isEmpty {
            canvas.put(0, dy - 1, String(repeating: "─", count: width), .hair)
        }
        let diffWidth = width - dx - 2
        if let diff = page.diff {
            let lines = shown(diff)
            for (offset, text) in lines.prefix(max(0, bottom - dy)).enumerated() {
                diffLine(&canvas, text, x: dx, y: dy + offset, width: diffWidth)
            }
            if page.cut || lines.count > bottom - dy {
                canvas.put(dx, bottom, "… more than fits; the box shows it all with rv box diff", .ghost)
            }
        } else if !files.isEmpty {
            canvas.put(dx, dy, "\(TermRunScreen.spin(state.now)) asking the box…", .mute)
        }
        let undo: (String, String) = page.span == .now || page.span == .all ? ("←→", "pick a turn to take files back") : ("u", "take back file")
        keys(&canvas, [("↑↓", "file"), ("←→", "which changes"), undo, ("esc", "back")], row: height - 1)
    }

    // MARK: - Rewind

    static func turnLabel(_ turn: TermRewindTurn) -> String {
        if turn.start { return "where the session began" }
        return turn.back == 1 ? "end of the newest turn" : "end of \(turn.back) turns back"
    }

    static func rewind(_ canvas: inout TermCanvas, _ state: TermState, _ page: TermRewind, calendar: Calendar) {
        let width = canvas.width, height = canvas.height
        header(&canvas, state, run: page.run, page: "rewind")
        canvas.segs(3, 3, [TermSpan("Rewind to which turn?", .fg, bold: true),
                           TermSpan("  Files go back inside the box. r brings them back.", .mute)], limit: width - 6)
        note(&canvas, state, row: 5)
        let top = 7, bottom = height - 2
        guard let turns = page.turns else {
            canvas.put(3, top, "\(TermRunScreen.spin(state.now)) asking the box…", .mute)
            return keys(&canvas, [("esc", "back")], row: height - 1)
        }
        if let why = page.unavailable { canvas.put(3, top, TermScreen.fit(why, width - 6), .soft) }
        let split = width >= splitWidth
        let listWidth = split ? min(52, width / 2 - 4) : width - 6
        let listRows = split ? bottom - top : min(turns.count, max(3, (bottom - top) / 2))
        let first = max(0, min(page.selected - listRows + 1, turns.count - listRows))
        for (offset, turn) in turns.dropFirst(first).prefix(listRows).enumerated() {
            let i = first + offset, y = top + offset, on = i == page.selected
            let pop = state.pop(i, arrived: page.arrived)
            guard pop != .hidden else { continue }
            if on { canvas.fill(3, y, listWidth, 1, .sel) }
            canvas.put(3, y, on ? "›" : " ", .go, bold: true)
            canvas.put(5, y, turnLabel(turn), on || pop == .lit ? .fg : .soft, bold: on || pop == .lit)
            let right = "\(TermScreen.clock(turn.ended, calendar: calendar, seconds: false)) · \(turn.files) file\(turn.files == 1 ? "" : "s")"
            canvas.put(3 + listWidth - right.count - 1, y, right, .mute)
        }
        let dx = split ? listWidth + 7 : 3
        var y = split ? top : top + listRows + 1
        if split {
            for row in top..<bottom { canvas.put(listWidth + 5, row, "│", .hair) }
        } else {
            canvas.put(0, y - 1, String(repeating: "─", count: width), .hair)
        }
        let detailWidth = width - dx - 2
        if let preview = page.preview, let turn = page.picked {
            let turnsWord = preview.turnsBack == 1 ? "1 turn" : "\(preview.turnsBack) turns"
            let head = preview.turnsBack == 0 && preview.total == 0
                ? "Nothing to take back from \(turnLabel(turn))."
                : "Takes back \(preview.turnsBack == 0 ? "the changes since" : turnsWord + " ·") \(preview.total) file\(preview.total == 1 ? "" : "s")"
            canvas.put(dx, y, TermScreen.fit(head, detailWidth), .fg, bold: true)
            y += 2
            let room = max(0, bottom - y - 3)
            for file in preview.files.prefix(room) {
                fileRow(&canvas, file, x: dx - 2, y: y, width: detailWidth + 2, on: false, pop: .settled)
                canvas.put(dx, y, "↶", .mute)
                y += 1
            }
            if preview.total > min(room, preview.files.count) {
                canvas.put(dx, y, "+ \(preview.total - min(room, preview.files.count)) more", .ghost)
                y += 1
            }
            canvas.put(dx, y + 1, TermScreen.fit("The agent's conversation doesn't go back, so tell it what you want next.", detailWidth), .mute)
        } else if let why = page.previewUnavailable {
            canvas.put(dx, y, TermScreen.fit(why, detailWidth), .soft)
            canvas.put(dx, y + 1, TermScreen.fit("⏎ asks again.", detailWidth), .mute)
        } else if !turns.isEmpty {
            canvas.put(dx, y, "\(TermRunScreen.spin(state.now)) asking what goes back…", .mute)
        }
        keys(&canvas, [("↑↓", "turn"), ("⏎", page.previewUnavailable == nil ? "rewind" : "ask again"), ("r", "redo the last rewind"), ("esc", "cancel")], row: height - 1)
    }
}
