#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVPolicy
import RVTheme

/// The bold look's picker (2026-12-20): arrow keys move, typing filters,
/// a preview sits under the list, Enter picks, Esc or Ctrl-C leaves with
/// nothing changed. Only for a person at a terminal: `available` is false
/// in a pipe, under an agent, in CI or with `RV_NO_MOTION`, and callers
/// then print the list and the exact command instead.
struct InkPicker {
    struct Item: Equatable, Sendable {
        /// The row as shown (may carry ink).
        var row: String
        /// What typing filters on.
        var search: String
        /// Lines shown under the list while this row is selected.
        var preview: [String]
    }

    enum Key: Equatable {
        case up, down, enter, cancel, backspace, character(Character), other
    }

    let ink: Ink
    var visibleRows = 8

    /// Whether a picker can run: stdin and stdout are terminals, and no
    /// agent, CI or no-motion request is in the environment.
    static func available(environment: [String: String]) -> Bool {
        isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
            && InkMotion.allowed(environment: environment, isTerminal: true)
            && AgentHostMarkers.underAnAgent(in: environment) == false
    }

    /// Runs the picker on this process's terminal. Returns the index of the
    /// picked item in `items`, or nil when the person left.
    func run(_ items: [Item]) -> Int? {
        guard items.isEmpty == false else { return nil }
        var original = termios()
        guard tcgetattr(STDIN_FILENO, &original) == 0 else { return nil }
        var raw = original
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
        MCPTerminalPicker.setControl(&raw, VMIN, 1)
        MCPTerminalPicker.setControl(&raw, VTIME, 0)
        guard tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else { return nil }
        defer { _ = tcsetattr(STDIN_FILENO, TCSANOW, &original) }
        let write: (String) -> Void = { FileHandle.standardOutput.write(Data($0.utf8)) }
        write("\u{1B}[?25l")
        defer { write("\u{1B}[?25h") }
        var state = State(count: items.count)
        var drawn = ""
        while true {
            let frame = render(items, state).joined(separator: "\n") + "\n"
            write(Self.erase(drawn, columns: terminalColumns(isTerminal: true)) + frame)
            drawn = frame
            let key = Self.readKey()
            switch state.apply(key, items: items) {
            case .keepGoing:
                continue
            case .picked(let index):
                write(Self.erase(drawn, columns: terminalColumns(isTerminal: true)))
                return index
            case .left:
                write(Self.erase(drawn, columns: terminalColumns(isTerminal: true)))
                return nil
            }
        }
    }

    /// Moves up over what `drawn` takes on screen and clears it. A long line
    /// wraps, so rows are counted, not lines.
    static func erase(_ drawn: String, columns: Int) -> String {
        drawn.isEmpty ? "" : "\r\u{1B}[\(InkSteps.rows(drawn, columns: columns))A\u{1B}[J"
    }

    /// The picker's lines for `state`: the rows (a window of
    /// `visibleRows`), a filter line when typing, a gap, the preview.
    func render(_ items: [Item], _ state: State) -> [String] {
        let shown = state.matches(items)
        var lines: [String] = []
        if shown.isEmpty {
            lines.append("  " + ink.detail("nothing matches “\(state.filter)”"))
        } else {
            let position = shown.firstIndex(of: state.selected) ?? 0
            let start = max(0, min(position - visibleRows / 2, shown.count - visibleRows))
            for index in shown[start..<min(shown.count, start + visibleRows)] {
                lines.append(index == state.selected
                    ? ink.command("❯ ") + ink.name(Ink.stripped(items[index].row))
                    : "  " + items[index].row)
            }
            if shown.count > visibleRows { lines.append("  " + ink.detail("\(shown.count) in all")) }
        }
        if state.filter.isEmpty == false { lines.append("  " + ink.detail("filter: ") + state.filter) }
        if shown.contains(state.selected), items[state.selected].preview.isEmpty == false {
            lines.append("")
            lines += items[state.selected].preview
        }
        return lines
    }

    /// The picker's state, apart from the terminal, so tests drive it.
    struct State: Equatable {
        var selected = 0
        var filter = ""
        let count: Int

        init(count: Int) { self.count = count }

        enum Outcome: Equatable { case keepGoing, picked(Int), left }

        func matches(_ items: [Item]) -> [Int] {
            guard filter.isEmpty == false else { return Array(items.indices) }
            let needle = filter.lowercased()
            return items.indices.filter { items[$0].search.lowercased().contains(needle) }
        }

        mutating func apply(_ key: Key, items: [Item]) -> Outcome {
            let shown = matches(items)
            switch key {
            case .up, .down:
                guard shown.isEmpty == false else { return .keepGoing }
                let at = shown.firstIndex(of: selected) ?? 0
                let next = key == .up ? max(0, at - 1) : min(shown.count - 1, at + 1)
                selected = shown[next]
            case .enter:
                return shown.contains(selected) ? .picked(selected) : .keepGoing
            case .cancel:
                return .left
            case .backspace:
                if filter.isEmpty == false { filter.removeLast() }
            case .character(let character):
                filter.append(character)
                if let first = matches(items).first, matches(items).contains(selected) == false { selected = first }
            case .other:
                break
            }
            return .keepGoing
        }
    }

    static func key(_ bytes: [UInt8]) -> Key {
        switch bytes {
        case [27, 91, 65], [27, 79, 65], [16]: return .up
        case [27, 91, 66], [27, 79, 66], [14]: return .down
        case [13], [10]: return .enter
        case [27], [3], [4]: return .cancel
        case [127], [8]: return .backspace
        default:
            guard bytes.first != 27, let text = String(bytes: bytes, encoding: .utf8),
                  let character = text.first, text.count == 1, character.isLetter || character.isNumber
                    || character.isPunctuation || character == " " || character == "/" || character == "~"
            else { return .other }
            return .character(character)
        }
    }

    private static func readKey() -> Key {
        var buffer = [UInt8](repeating: 0, count: 16)
        let count = read(STDIN_FILENO, &buffer, buffer.count)
        guard count > 0 else { return .cancel }
        return key(Array(buffer.prefix(count)))
    }
}

extension Ink {
    /// `text` with its SGR escapes removed.
    static func stripped(_ text: String) -> String {
        InkSteps.stripEscapes(text)
    }
}
