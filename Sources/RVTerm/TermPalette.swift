import Foundation

/// `ctrl-k`: every action rv term can take right now, by name. Typing
/// narrows the list, ↑↓ picks, ⏎ does it exactly as its key would.
public struct TermPaletteState: Equatable, Sendable {
    /// What has been typed.
    public var query = ""
    /// The picked row, counted in the narrowed list.
    public var selection = 0

    public init(query: String = "", selection: Int = 0) {
        self.query = query
        self.selection = selection
    }
}

/// One action in the palette.
public struct TermPaletteItem: Equatable, Sendable {
    /// The key that does the same thing ("h"), shown at the left.
    public var key: String
    public var title: String
    /// A dim word at the right ("finished", "2 waiting").
    public var detail: String?
    /// What ⏎ presses.
    public var input: TermInput
    /// Extra words the query matches ("undo rewind").
    public var words: String

    public init(key: String, title: String, detail: String? = nil, input: TermInput, words: String = "") {
        self.key = key
        self.title = title
        self.detail = detail
        self.input = input
        self.words = words
    }

    /// Every word of `query` is in the title, the key words or the detail.
    func matches(_ query: String) -> Bool {
        let haystack = "\(title) \(words) \(detail ?? "")".lowercased()
        return query.lowercased().split(separator: " ").allSatisfy { haystack.contains($0) }
    }
}

public enum TermPalette {
    /// Rows shown at most; the rest are a query away.
    public static let shownLimit = 10

    /// The actions that do something now: the selected run's first, then
    /// any request waiting, then the views.
    public static func items(_ state: TermState) -> [TermPaletteItem] {
        var items: [TermPaletteItem] = []
        let onRun = state.shownRun
        let run = onRun ?? (state.navigation.current == .glance ? state.glanceRuns[safe: state.glanceRunIndex] : nil)
        if let run {
            let agent = run.facts.agent
            let folder = TermRunScreen.home(run.facts.project)
            if onRun == nil {
                items.append(TermPaletteItem(key: "⏎", title: "Open run \(run.id)", detail: "\(agent) in \(folder)",
                                             input: .enter, words: "run page details"))
            }
            if run.isRunning {
                items.append(TermPaletteItem(key: "c", title: "Changes in \(folder)", detail: "file by file",
                                             input: .changes, words: "diff files take back undo file"))
                if onRun != nil, !run.facts.turns.isEmpty {
                    items.append(TermPaletteItem(key: "u", title: "Undo \(agent)'s newest turn", detail: "asks first",
                                                 input: .undo, words: "rewind turn back"))
                }
                items.append(TermPaletteItem(key: "U", title: "Rewind \(agent) to any turn…", detail: "shows what goes back",
                                             input: .rewind, words: "undo turn back time"))
                items.append(TermPaletteItem(key: "r", title: "Redo the last rewind", input: .redo, words: "undo again forward"))
            } else {
                items.append(TermPaletteItem(key: "e", title: "Reopen \(agent)'s conversation in \(folder)",
                                             detail: TermEnter.arguments(for: agent) == nil ? "not for \(agent) yet" : nil,
                                             input: .enterAgent, words: "enter resume continue agent session"))
                items.append(TermPaletteItem(key: "h", title: "Bring \(folder) home", detail: "rv box done",
                                             input: .bringHome, words: "home review keep"))
                if onRun == nil {
                    items.append(TermPaletteItem(key: "x", title: "Close run \(run.id)", detail: "hides it",
                                                 input: .close, words: "hide remove"))
                }
            }
        }
        if let folder = state.newAgentFolder {
            let place = TermRunScreen.home(folder)
            for agent in TermEnter.agents {
                items.append(TermPaletteItem(key: agent == TermEnter.agents[0] ? "n" : " ", title: "New \(agent) in \(place)",
                                             detail: "in its own box", input: .newAgent(agent), words: "new start agent box"))
            }
        }
        if let ask = state.waiting.first {
            let more = state.waiting.count > 1 ? "\(state.waiting.count) waiting" : nil
            items.append(TermPaletteItem(key: "a", title: "Allow: \(ask.summary)", detail: more ?? ask.agent,
                                         input: .allow, words: "ask request approve yes"))
            items.append(TermPaletteItem(key: "d", title: "Deny: \(ask.summary)", detail: ask.agent,
                                         input: .deny, words: "ask request refuse no"))
        }
        items += [
            TermPaletteItem(key: "1", title: "Glance", input: .navigation(.digit(1)), words: "home view"),
            TermPaletteItem(key: "2", title: "Stream", detail: "every command", input: .navigation(.digit(2)), words: "log view"),
            TermPaletteItem(key: "3", title: "Needs you", detail: state.waiting.isEmpty ? nil : "\(state.waiting.count) waiting",
                            input: .navigation(.digit(3)), words: "asks requests view"),
            TermPaletteItem(key: "f", title: state.wouldStopsOnly ? "Show everything" : "Only stops and would-stops",
                            input: .filter, words: "filter stream"),
            TermPaletteItem(key: "b", title: state.boxOnly ? "Every agent" : "Only box lines", input: .boxOnly,
                            words: "filter stream wall"),
            TermPaletteItem(key: "w", title: "Why the latest risky command", input: .why, words: "explain stop"),
            TermPaletteItem(key: "?", title: "All keys", input: .keys, words: "help shortcuts"),
            TermPaletteItem(key: "q", title: "Quit rv term", input: .quit, words: "exit close"),
        ]
        return items
    }

    /// The rows the query leaves.
    public static func shown(_ state: TermState, _ palette: TermPaletteState) -> [TermPaletteItem] {
        let query = palette.query.trimmingCharacters(in: .whitespaces)
        let all = items(state)
        return query.isEmpty ? all : all.filter { $0.matches(query) }
    }
}

extension TermState {
    /// A key while the palette is open. Letters type; ↑↓ pick; ⏎ does the
    /// picked action; esc or ctrl-k close.
    mutating func pressPalette(_ palette: TermPaletteState, _ input: TermInput, width: Int) -> Bool {
        var palette = palette
        let count = TermPalette.shown(self, palette).count
        switch input {
        case .character(let character):
            palette.query.append(character)
            palette.selection = 0
        case .navigation(.space):
            palette.query.append(" ")
        case .backspace:
            if !palette.query.isEmpty { palette.query.removeLast() }
            palette.selection = 0
        case .up:
            palette.selection = max(0, palette.selection - 1)
        case .down, .navigation(.tab):
            palette.selection = min(max(0, count - 1), palette.selection + 1)
        case .enter:
            sheet = nil
            guard let item = TermPalette.shown(self, palette)[safe: palette.selection] else { return true }
            return press(item.input, width: width)
        case .navigation(.escape), .palette:
            sheet = nil
            return true
        default:
            break
        }
        sheet = .palette(palette)
        return true
    }
}

extension TermInput {
    /// What a typed key does outside the palette; nil when nothing.
    public static func command(for character: Character) -> TermInput? {
        switch character {
        case "1", "2", "3": .navigation(.digit(character.wholeNumberValue ?? 1))
        case "j": .down
        case "k": .up
        case "l": .right
        case "f": .filter
        case "?": .keys
        case "G": .startGuarding
        case "a": .allow
        case "d": .deny
        case "q": .quit
        case "u": .undo
        case "b": .boxOnly
        case "h": .bringHome
        case "w": .why
        case "x": .close
        case "e": .enterAgent
        case "c": .changes
        case "U": .rewind
        case "r": .redo
        case "y": .yes
        case "n": .newAgent(nil)
        default: nil
        }
    }
}
