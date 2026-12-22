import Foundation
import RVTheme

/// `rv box list` open at the person's terminal: which row the cursor is
/// on, which are open or ticked, and what rv asks before it closes one.
/// Pure; `BoxBoardRun` reads the keys, closes the boxes and draws it.
struct BoxBoard: Equatable, Sendable {
    enum Key: Equatable, Sendable { case up, down, left, right, enter, space, close, yes, no, leave, other }

    enum Effect: Equatable, Sendable {
        case none
        /// Leave; the list stays on screen.
        case leave
        /// Close these now: every question was answered yes.
        case close([BoxRow])
    }

    /// One line under the list about a close.
    enum Note: Equatable, Sendable {
        case doing(String)
        case done(String, String)
        case failed(String, String)
        case quiet(String)
        case next(command: String, words: String)
    }

    struct Ask: Equatable, Sendable {
        enum About: Equatable, Sendable { case ending, freeing }
        var about: About
        var question: String
        var rows: [BoxRow]
        /// True while Yes is the answer under the cursor.
        var yes = true
    }

    private(set) var rows: [BoxRow]
    private(set) var cursor: String?
    private(set) var opened: String?
    private(set) var ticks: Set<String> = []
    private(set) var ask: Ask?
    /// While boxes close, keys wait.
    var busy = false
    var notes: [Note] = []
    var home: String?
    var now: Date

    init(rows: [BoxRow], home: String?, now: Date) {
        self.rows = rows
        self.home = home
        self.now = now
        cursor = rows.first?.id
    }

    /// New rows, the cursor and ticks kept with the boxes they were on.
    mutating func update(_ next: [BoxRow], now: Date) {
        let at = rows.firstIndex { $0.id == cursor } ?? 0
        rows = next
        self.now = now
        let ids = Set(next.map(\.id))
        ticks.formIntersection(ids)
        if let opened, ids.contains(opened) == false { self.opened = nil }
        if let cursor, ids.contains(cursor) { return }
        cursor = next.isEmpty ? nil : next[min(at, next.count - 1)].id
    }

    mutating func remove(_ id: String) { update(rows.filter { $0.id != id }, now: now) }

    mutating func press(_ key: Key) -> Effect {
        if let ask { return answer(ask, key) }
        if busy { return .none }
        if key != .leave, key != .other { notes = [] }
        let at = rows.firstIndex { $0.id == cursor } ?? 0
        switch key {
        case .leave:
            opened = nil
            ticks = []
            notes = []
            return .leave
        case .up where rows.isEmpty == false: cursor = rows[(at + rows.count - 1) % rows.count].id
        case .down where rows.isEmpty == false: cursor = rows[(at + 1) % rows.count].id
        case .enter: opened = opened == cursor ? nil : cursor
        case .space:
            guard let cursor else { break }
            if ticks.remove(cursor) == nil { ticks.insert(cursor) }
        case .close: return close(ticks.isEmpty ? rows.filter { $0.id == cursor } : rows.filter { ticks.contains($0.id) })
        case .up, .down, .left, .right, .yes, .no, .other: break
        }
        return .none
    }

    private mutating func close(_ picked: [BoxRow]) -> Effect {
        guard picked.isEmpty == false else { return .none }
        opened = nil
        if let question = BoxCloseWords.endQuestion(picked, home: home, now: now) {
            ask = Ask(about: .ending, question: question, rows: picked)
            return .none
        }
        return askToFree(picked)
    }

    private mutating func askToFree(_ picked: [BoxRow]) -> Effect {
        guard let question = BoxCloseWords.freeQuestion(picked, home: home, now: now) else { return .close(picked) }
        ask = Ask(about: .freeing, question: question, rows: picked)
        return .none
    }

    private mutating func answer(_ ask: Ask, _ key: Key) -> Effect {
        let yes: Bool
        switch key {
        case .left, .right:
            self.ask?.yes.toggle()
            return .none
        case .enter: yes = ask.yes
        case .yes: yes = true
        case .no, .leave: yes = false
        case .up, .down, .space, .close, .other: return .none
        }
        self.ask = nil
        guard yes else {
            notes = [.quiet("Nothing closed.")]
            return .none
        }
        return ask.about == .ending ? askToFree(ask.rows) : .close(ask.rows)
    }

    /// The frame. `spinner` is the frame of anything still going.
    func lines(_ view: BoxListView, spinner: String) -> [String] {
        let ink = view.ink
        var lines = [view.header(), ""]
        for row in rows {
            let drawn = view.lines(row, ticked: ticks.contains(row.id))
            lines += row.id == cursor && busy == false
                ? drawn.map { ink.selected($0, width: view.width) } : drawn
            if opened == row.id { lines += view.details(row) + [""] }
        }
        if rows.isEmpty { lines.append("  " + ink.detail(BoxListView.cut(BoxListView.none, view.width - 2))) }
        if lines.last != "" { lines.append("") }
        for note in notes { lines.append(Self.line(note, view: view, spinner: spinner)) }
        if let ask {
            lines += Ink.wrapped(ask.question, width: view.width - 2, maxLines: 4).map { "  " + $0 }
            lines.append("  " + (ask.yes ? ink.name("Yes") : ink.detail("yes")) + "  "
                + (ask.yes ? ink.detail("no") : ink.name("No")))
        } else if busy == false {
            if notes.isEmpty == false { lines.append("") }
            lines += rows.isEmpty ? view.next() : ["  " + ink.detail(keys(view))]
        }
        return lines
    }

    private func keys(_ view: BoxListView) -> String {
        let open = opened != nil && opened == cursor ? "fold" : "open"
        let close = ticks.isEmpty ? "x close" : "x close \(ticks.count)"
        return view.isNarrow
            ? "↑↓ move  ⏎ \(open)  \(close)  esc done"
            : "↑↓ move   ⏎ \(open)   space tick   \(close)   esc done"
    }

    static func line(_ note: Note, view: BoxListView, spinner: String) -> String {
        let ink = view.ink, room = view.width - 4
        func pair(_ text: String, _ after: String) -> String {
            let text = BoxListView.cut(text, room)
            let left = room - text.count - 2
            return left < 8 || after.isEmpty ? text : text + "  " + ink.detail(BoxListView.cut(after, left))
        }
        switch note {
        case .doing(let text): return "  \(ink.command(spinner)) " + ink.detail(BoxListView.cut(text, room))
        case .done(let text, let after): return "  \(ink.done) " + pair(text, after)
        case .failed(let text, let after): return "  \(ink.stopped) " + pair(text, after)
        case .quiet(let text): return "  " + ink.detail(BoxListView.cut(text, room))
        case .next(let command, let words):
            return "  \(ink.hintMark) " + ink.command(command) + "   "
                + ink.detail(BoxListView.cut(words, max(8, room - command.count - 3)))
        }
    }

    static func key(_ bytes: [UInt8]) -> Key {
        switch bytes {
        case [27, 91, 65], [27, 79, 65], [UInt8(ascii: "k")]: .up
        case [27, 91, 66], [27, 79, 66], [UInt8(ascii: "j")]: .down
        case [27, 91, 68], [27, 79, 68]: .left
        case [27, 91, 67], [27, 79, 67], [9]: .right
        case [13], [10]: .enter
        case [32]: .space
        case [UInt8(ascii: "x")]: .close
        case [UInt8(ascii: "y")], [UInt8(ascii: "Y")]: .yes
        case [UInt8(ascii: "n")], [UInt8(ascii: "N")]: .no
        case [27], [3], [4], [UInt8(ascii: "q")]: .leave
        default: .other
        }
    }
}
