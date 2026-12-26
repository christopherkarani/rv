#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVService
import RVTheme

/// `rv packs` at a terminal (mockup
/// https://claude.ai/artifact/FT3RpTFMGdnJgQCyQoQitz, approved 22 Dec
/// 2026): every tool, found by typing its name, its kind or a command.
/// Moving shows what a tool stops; Tab marks several; Enter turns on what
/// is marked, or this one. The list only ever adds protection: Enter on a
/// tool that is on opens its page, where turning it off asks the owner.
///
/// The same rules as `InkPicker` (`InkPicker.available`): only for a person
/// at a terminal; everyone else gets `PacksText`'s plain lines.
struct PacksBrowser {
    enum Outcome: Equatable {
        case turnOn([PackTool])
        case open(PackTool)
        case fix(CustomPackProblem)
        case rule(String)
        case left
    }

    enum Key: Equatable {
        case up, down, pageUp, pageDown, enter, tab, escape, quit, backspace, clear, text(String), other
    }

    let ink: Ink
    let list: PackToolList
    var observing = false
    /// The sentence rule rv can save for what was typed, or nil.
    var rule: (String) -> String? = { _ in nil }

    /// Rows the frame needs besides the list, the cursor's own row under it
    /// included (without it the top line scrolls away on every key).
    static let fixedRows = 15
    static let listRows = 4...14
    static let minimumRows = fixedRows + listRows.lowerBound
    /// Narrower, the header and footer would wrap and the frame jump.
    static let minimumColumns = 60

    // MARK: State

    struct State: Equatable {
        var typed: String
        var selected = 0
        var marked: [PackID] = []

        init(typed: String = "") { self.typed = typed }
    }

    /// One line the arrows can stop on.
    enum Choice: Equatable {
        case broken(CustomPackProblem)
        case tool(PackToolList.Hit)
    }

    func sections(_ state: State) -> [(title: String, choices: [Choice])] {
        let found = list.search(state.typed).map { ($0.title, $0.hits.map(Choice.tool)) }
        guard list.broken.isEmpty == false, Self.isBlank(state.typed) else { return found }
        return [("Didn't load", list.broken.map(Choice.broken))] + found
    }

    func choices(_ state: State) -> [Choice] { sections(state).flatMap(\.choices) }

    /// Applies `key`; an outcome ends the list.
    func apply(_ key: Key, to state: inout State) -> Outcome? {
        let choices = choices(state)
        let current = choices.indices.contains(state.selected) ? choices[state.selected] : nil
        func move(_ by: Int) { state.selected = max(0, min(choices.count - 1, state.selected + by)) }
        switch key {
        case .up: move(-1)
        case .down: move(1)
        case .pageUp: move(-Self.listRows.upperBound)
        case .pageDown: move(Self.listRows.upperBound)
        case .text(let text):
            state.typed += text
            state.selected = 0
        case .backspace:
            if state.typed.isEmpty == false { state.typed.removeLast() }
            state.selected = 0
        case .clear:
            state.typed = ""
            state.selected = 0
        case .tab:
            guard case .tool(let hit)? = current, hit.tool.state != .on else { return nil }
            if let at = state.marked.firstIndex(of: hit.tool.id) {
                state.marked.remove(at: at)
            } else {
                state.marked.append(hit.tool.id)
            }
            move(1)
        case .enter:
            if state.marked.isEmpty == false {
                return .turnOn(state.marked.compactMap { id in list.tools.first { $0.id == id } })
            }
            switch current {
            case .tool(let hit)?: return hit.tool.state == .on ? .open(hit.tool) : .turnOn([hit.tool])
            case .broken(let problem)?: return .fix(problem)
            case nil: return rule(state.typed).map(Outcome.rule)
            }
        case .escape:
            guard state.typed.isEmpty else {
                state.typed = ""
                state.selected = 0
                return nil
            }
            return .left
        case .quit: return .left
        case .other: break
        }
        return nil
    }

    private static func isBlank(_ text: String) -> Bool { text.allSatisfy(\.isWhitespace) }

    // MARK: Frame

    /// The whole frame for `state`, always the same number of lines so
    /// nothing jumps; no line is wider than `columns`.
    func render(_ state: State, columns: Int, rows: Int) -> [String] {
        let width = max(40, min(columns - 1, 100))
        let height = max(Self.listRows.lowerBound, min(Self.listRows.upperBound, rows - Self.fixedRows))
        let choices = choices(state)
        let current = choices.indices.contains(state.selected) ? choices[state.selected] : nil
        var lines = [
            ink.header("packs", state: observing ? .watching : .on,
                       right: "\(list.onCount) of \(list.tools.count) on" + (observing ? " · watching, nothing stops" : ""),
                       width: width),
            "",
            searchLine(state, count: choices.count, width: width),
            "",
        ]
        lines += Self.padded(rowLines(state, height: height, width: width), to: height)
        lines.append("")
        lines += Self.padded(preview(current, state: state, width: width), to: 7)
        lines += ["", footer(current, state: state)]
        return lines
    }

    private func searchLine(_ state: State, count: Int, width: Int) -> String {
        guard state.typed.isEmpty == false else {
            return ink.command("›") + " " + ink.command("▏") + ink.detail("a tool, or a command you're worried about")
        }
        let found = count == 0 ? "no tools" : count == 1 ? "1 tool" : "\(count) tools"
        // A long paste keeps its end, where the typing is.
        let room = width - 4 - found.count - 2
        let shown = DisplayedText.field(state.typed)
        let typed = shown.count > room ? "…" + shown.suffix(room - 1) : shown
        let gap = max(2, width - 3 - typed.count - found.count)
        return ink.command("›") + " " + ink.name(typed) + ink.command("▏") + String(repeating: " ", count: gap) + ink.detail(found)
    }

    /// The part of the list around the selection, headings included.
    private func rowLines(_ state: State, height: Int, width: Int) -> [String] {
        var lines: [String] = []
        var selectedLine = 0
        var index = 0
        let names = min(20, (list.tools.map(\.name.count).max() ?? 0) + 2)
        for section in sections(state) {
            if section.title.isEmpty == false { lines.append("    " + ink.detail(section.title)) }
            for choice in section.choices {
                if index == state.selected { selectedLine = lines.count }
                lines.append(row(choice, isSelected: index == state.selected, state: state, names: names, width: width))
                index += 1
            }
        }
        // The first row keeps its heading in view.
        if state.selected == 0 { return Array(lines.prefix(height)) }
        let start = max(0, min(selectedLine - height / 2, lines.count - height))
        return Array(lines[start..<min(lines.count, start + height)])
    }

    private func row(_ choice: Choice, isSelected: Bool, state: State, names: Int, width: Int) -> String {
        let pointer = isSelected ? ink.command("❯") : " "
        switch choice {
        case .broken(let problem):
            let name = PacksText.name(problem)
            let why = Self.fit(DisplayedText.field(problem.why), max(0, width - 4 - name.count - 2))
            return "\(pointer) \(ink.watched) \(ink.name(name))  \(ink.detail(why))"
        case .tool(let hit):
            let tool = hit.tool
            let mark = switch tool.state {
            case _ where state.marked.contains(tool.id): ink.command("◉")
            case .on: observing ? ink.watched : ink.good("●")
            case .part: ink.watched
            case .off: tool.isHere ? "○" : ink.detail("○")
            }
            let packs = switch tool.state {
            case .part(let on, let total): "\(on) of \(total) on"
            case .on, .off: tool.packIDs.count > 1 ? "\(tool.packIDs.count) packs" : ""
            }
            let name = Self.fit(DisplayedText.field(tool.name), names - 1)
            let gap = String(repeating: " ", count: names - name.count)
            let room = width - 4 - names - (packs.isEmpty ? 0 : packs.count + 2)
            let line = room < 12 ? "" : Self.fit(DisplayedText.field(hit.command ?? tool.line), room)
            let shown = isSelected ? ink.name(name) : name
            var text = "\(pointer) \(mark) \(shown)\(gap)\(ink.detail(line))"
            if packs.isEmpty == false {
                text += String(repeating: " ", count: max(2, width - 4 - names - line.count - packs.count))
                    + (tool.isPart ? ink.warn(packs) : ink.detail(packs))
            }
            return text
        }
    }

    /// What the selected line stops, and what keeps running.
    private func preview(_ choice: Choice?, state: State, width: Int) -> [String] {
        switch choice {
        case .broken(let problem)?:
            return [ink.name(PacksText.name(problem)) + "  " + ink.detail("isn't stopping what it says"),
                    "", "  " + Self.fit(DisplayedText.field(problem.why), width - 2)]
        case .tool(let hit)?:
            let tool = hit.tool
            let state: String = switch tool.state {
            case .on: observing ? "on, only watching" : "on"
            case .off: tool.isHere ? "off · on this Mac" : "off"
            case .part(let on, let total): "\(on) of \(total) packs on"
            }
            let name = DisplayedText.field(tool.name)
            let about = Self.fit("\(state) · stops agents \(DisplayedText.field(tool.line))", width - name.count - 2)
            var lines = [ink.name(name) + "  " + ink.detail(about)]
            let stops = (hit.command.map { [$0] } ?? []) + tool.stops.filter { $0 != hit.command }
            for (index, stop) in stops.prefix(4).enumerated() {
                let text = Self.fit(DisplayedText.field(stop), width - 4)
                lines.append("  \(ink.stopped) \(index == 0 && hit.command != nil ? ink.name(text) : text)")
            }
            if stops.count > 4 { lines.append("  " + ink.detail("+ \(stops.count - 4) more")) }
            if tool.runs.isEmpty == false {
                lines.append("  \(ink.done) \(ink.detail("still runs"))  "
                    + Self.fit(tool.runs.map(DisplayedText.field).joined(separator: ", "), width - 16))
            }
            return lines
        case nil:
            let typed = DisplayedText.field(state.typed.trimmingCharacters(in: .whitespaces))
            let tool = typed.split(separator: " ").first.map(String.init) ?? typed
            if let sentence = rule(state.typed) {
                return [ink.name(Self.fit("rv has no \(tool) pack.", width)),
                        ink.detail("You can still stop a command by saying it:"), "",
                        "  " + ink.command(Self.fit("rv protect \"\(sentence)\"", width - 2))]
            }
            let stem = PacksText.packName(tool)
            return [ink.name(Self.fit("rv has no \(tool) pack.", width)),
                    ink.detail("You can start one of your own:"), "",
                    "  " + ink.command(Self.fit("rv packs new \(stem)", width - 2))]
        }
    }

    private func footer(_ choice: Choice?, state: State) -> String {
        func key(_ name: String, _ what: String) -> String { ink.name(name) + " " + ink.detail(what) }
        var keys: [String] = []
        if state.marked.isEmpty == false {
            keys.append(key("↵", "turn on \(state.marked.count)"))
        } else {
            switch choice {
            case .tool(let hit)?:
                keys.append(key("↵", hit.tool.state == .on ? "open its page" : hit.tool.isPart ? "turn on the rest" : "turn on"))
            case .broken?: keys.append(key("↵", "show what's wrong"))
            case nil: if rule(state.typed) != nil { keys.append(key("↵", "add this rule")) }
            }
        }
        if case .tool? = choice { keys += [key("tab", "mark several"), key("↑↓", "move")] }
        keys.append(key("esc", state.typed.isEmpty ? "leave" : "clear"))
        return keys.joined(separator: "   ")
    }

    static func fit(_ text: String, _ width: Int) -> String {
        text.count <= width ? text : width < 2 ? "" : String(text.prefix(width - 1)) + "…"
    }

    private static func padded(_ lines: [String], to count: Int) -> [String] {
        Array(lines.prefix(count)) + Array(repeating: "", count: max(0, count - lines.count))
    }

    // MARK: Terminal

    /// Runs the list on this process's terminal and clears it when done.
    func run(typed: String = "", marked: [PackID] = []) -> Outcome {
        var original = termios()
        guard tcgetattr(STDIN_FILENO, &original) == 0 else { return .left }
        var raw = original
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
        MCPTerminalPicker.setControl(&raw, VMIN, 1)
        MCPTerminalPicker.setControl(&raw, VTIME, 0)
        guard tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else { return .left }
        defer { _ = tcsetattr(STDIN_FILENO, TCSANOW, &original) }
        let write: (String) -> Void = { FileHandle.standardOutput.write(Data($0.utf8)) }
        write(InkCursor.hideCursor)
        defer { write(InkCursor.showCursor) }
        var state = State(typed: typed)
        state.marked = marked
        var drawn = 0
        while true {
            let frame = render(state, columns: terminalColumns(isTerminal: true), rows: terminalRows(isTerminal: true))
            let erase = drawn > 0 ? InkCursor.erase(rows: drawn) : ""
            write(erase + frame.joined(separator: "\n") + "\n")
            drawn = frame.count
            for key in Self.readKeys() {
                if let outcome = apply(key, to: &state) {
                    write(InkCursor.erase(rows: drawn))
                    return outcome
                }
            }
        }
    }

    private static func readKeys() -> [Key] {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = read(STDIN_FILENO, &buffer, buffer.count)
        guard count > 0 else { return [.quit] }
        return keys(Array(buffer.prefix(count)))
    }

    /// The keys in one read. A paste arrives as one run of text; its line
    /// breaks become spaces, so pasting a command never presses Enter.
    static func keys(_ bytes: [UInt8]) -> [Key] {
        switch bytes {
        case [27, 91, 65], [27, 79, 65], [16]: return [.up]
        case [27, 91, 66], [27, 79, 66], [14]: return [.down]
        case [27, 91, 53, 126]: return [.pageUp]
        case [27, 91, 54, 126]: return [.pageDown]
        case [13], [10]: return [.enter]
        case [9]: return [.tab]
        case [27]: return [.escape]
        case [3], [4]: return [.quit]
        case [127], [8]: return [.backspace]
        case [21]: return [.clear]
        default: break
        }
        if bytes.first == 27 {
            // Arrows held down arrive several to a read. One sequence this
            // list has no use for (Home, a shifted arrow) is nothing: split
            // again it would be itself, forever.
            let sequences = bytes.split(separator: 27)
            return sequences.count > 1 ? sequences.flatMap { keys([27] + $0) } : [.other]
        }
        if bytes.allSatisfy({ $0 == 127 || $0 == 8 }) { return bytes.map { _ in .backspace } }
        let text = String(decoding: bytes, as: UTF8.self)
            .map { $0.isNewline || $0 == "\t" ? " " : $0 }
            .filter { character in character.unicodeScalars.allSatisfy { $0.properties.generalCategory != .control } }
        return text.isEmpty ? [.other] : [.text(String(text))]
    }
}
