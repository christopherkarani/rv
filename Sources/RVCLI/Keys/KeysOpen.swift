import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVPolicy
import RVSecrets
import RVTheme

/// `rv keys` at the owner's own terminal: a list that stays open, with one
/// key's page behind each row, as the approved page plays it
/// (https://claude.ai/artifact/8BPVYxVbq3LwJcGBQSe4oE, 22 Dec 2026). Piped,
/// or run by an agent, `rv keys` prints instead, and no ending shows.
enum KeysOpen {
    /// A row the person can stand on.
    struct Item: Equatable, Sendable {
        var service: String
        /// False for a key the project lists and rv doesn't have.
        var kept = true
    }

    enum Action: Equatable, Sendable {
        case add(String?)
        case swap(String), remove(String), copy(String)
        case leave
    }

    /// Where the person is, apart from the terminal, so tests drive it.
    struct State: Equatable {
        var at = 0
        /// The service whose page is open.
        var page: String?
        /// One line about what was just done.
        var note: String?

        mutating func apply(_ key: InkScreen.Key, items: [Item]) -> Action? {
            note = nil
            let here = items.indices.contains(at) ? items[at] : nil
            if let page {
                switch key {
                case .back: self.page = nil
                case .letter("c"): return .copy(page)
                case .letter("s"): return .swap(page)
                case .letter("x"): return .remove(page)
                case .quit: return .leave
                default: break
                }
                return nil
            }
            switch key {
            case .up where items.isEmpty == false: at = (at + items.count - 1) % items.count
            case .down where items.isEmpty == false: at = (at + 1) % items.count
            case .enter:
                guard let here else { return nil }
                guard here.kept else { return .add(here.service) }
                page = here.service
            case .letter("a"): return .add(nil)
            case .letter("x"): return here.flatMap { $0.kept ? .remove($0.service) : nil }
            case .back, .quit, .letter("q"): return .leave
            default: break
            }
            return nil
        }

        /// Keeps the person's place once the list has changed.
        mutating func settle(from before: [Item], to items: [Item]) {
            if before.indices.contains(at), let same = items.firstIndex(where: { $0.service == before[at].service }) {
                at = same
            } else {
                at = max(0, min(at, items.count - 1))
            }
            if let page, items.contains(where: { $0.service == page && $0.kept }) == false { self.page = nil }
        }
    }

    // MARK: Draw

    /// What the screen shows, read once and again after every change.
    struct View {
        var state: KeysWordsRun.State
        var around: KeyUsers.Around
        var header: String
        var lines: [KeysBoard.Line]
        var now: Date

        var items: [Item] {
            lines.compactMap(\.service).map { id in
                Item(service: id, kept: state.secrets.contains { KeyBook.service(named: $0.name).id == id })
            }
        }
    }

    static let listKeys = "↑↓ move   ⏎ open   a add   x remove   esc"
    static let pageKeys = "c copy   s swap for a new one   x remove   esc back"

    static func frame(_ state: State, _ view: View, ink: Ink, width: Int) -> InkScreen.Frame {
        let note = state.note.map { ["  " + $0, ""] } ?? []
        if let page = state.page, let (service, mine) = KeysWordsRun.kept(page, in: view.state.secrets) {
            let input = KeysWordsRun.input(service, mine, view.state, around: view.around, endings: true, now: view.now)
            return .init(lines: KeyPage.body(input, ink: ink, width: width, now: view.now) + note + ["  " + ink.detail(pageKeys)])
        }
        var lines = [view.header, ""], at: Int?, row = 0
        for line in view.lines {
            guard line.service != nil else {
                lines.append(line.text)
                continue
            }
            if row == state.at { at = lines.count }
            lines.append(row == state.at ? ink.picked(line.text, width: width) : line.text)
            row += 1
        }
        if row == 0 { lines += ["  " + ink.detail("No keys yet. Copy one, then press a."), ""] }
        return .init(lines: lines + note + ["  " + ink.detail(listKeys)], at: at)
    }

    /// What stays on screen once the person has left.
    static func left(_ view: View) -> [String] {
        var lines = [view.header, ""] + view.lines.map(\.text)
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines
    }

    // MARK: Run

    /// Opens the list, or one service's page, until the person leaves.
    static func run(
        opening service: String?, home: HomeDirectory, secrets: SecretsEnvironment, directory: URL, screen: ProtectScreen
    ) async -> Int32 {
        let ink = screen.ink, width = screen.width
        let homeURL = URL(fileURLWithPath: home.rawValue, isDirectory: true)
        func read() -> View? {
            guard case .success(let state) = KeysWordsRun.state(secrets, now: Date()) else { return nil }
            let list = KeysWordsRun.list(state, directory: directory, home: homeURL, ink: ink, width: width, now: Date())
            return View(
                state: state, around: .live(home: home, configDirectory: secrets.configDirectory), header: list.header, lines: list.lines,
                now: Date())
        }
        guard var view = read() else { return 1 }
        var state = State(page: service)
        if let service, let at = view.items.firstIndex(where: { $0.service == service }) { state.at = at }
        var open = InkScreen(columns: terminalColumns(isTerminal: true), rows: terminalRows(isTerminal: true))
        while true {
            let items = view.items
            let action = open.run(
                frame: { frame(state, view, ink: ink, width: width) }, apply: { state.apply($0, items: items) }) ?? .leave
            var steps = screen.steps()
            var code: Int32 = 0
            switch action {
            case .leave:
                open.draw(.init(lines: left(view)))
                return 0
            case .copy(let id):
                state.note = await KeyCopy.run(
                    id, view.state, secrets: secrets, ink: ink,
                    waiting: { words in
                        // Linux asks for the password on this terminal.
                        guard let words else { return open.erase() }
                        state.note = words
                        open.draw(frame(state, view, ink: ink, width: width))
                    },
                    ask: { choice in
                        open.erase()
                        let answer = choice.ask()
                        // The answered question gives its line back to the page.
                        CommandContext.writeStdout(InkCursor.up(1) + InkCursor.clearLine)
                        return answer
                    })
                continue
            case .swap(let id) where id == "chatgpt":
                state.note = ink.detail("rv auth codex login signs in again.")
                continue
            case .swap(let id), .remove(let id):
                open.erase()
                let title = KeysBoard.field(KeysWordsRun.kept(id, in: view.state.secrets)?.service.title ?? id)
                let swaps = action == .swap(id)
                steps.line(ink.header("keys · \(title)", state: .watching, right: swaps ? "swap" : "remove", width: width))
                code = swaps
                    ? await KeyAddRun.run(
                        .init(word: id, rotate: true), secrets: secrets, directory: directory, home: homeURL, steps: &steps, seams: .live(home))
                    : await KeysRemoveRun.run(
                        id, secrets: secrets, steps: &steps, seams: .live(.open, home: home, configDirectory: secrets.configDirectory))
            case .add(let id):
                open.erase()
                steps.line(ink.header("keys add", width: width))
                code = await KeyAddRun.run(
                    .init(word: id), secrets: secrets, directory: directory, home: homeURL, steps: &steps, seams: .live(home))
            }
            // Ctrl-C leaves rv, not just the question it was asking.
            if code == 130 { return code }
            guard let after = read() else { return 1 }
            if after.state.secrets != view.state.secrets || after.state.facts != view.state.facts { back() }
            CommandContext.writeStdout("\n")
            state.settle(from: view.items, to: after.items)
            view = after
        }
    }

    /// `⏎ back to your keys`: what was just done stays until it is read.
    private static func back() {
        CommandContext.writeStdout("\n  ⏎ back to your keys")
        InkRaw.hold(.untilAKey) {
            while [.enter, .back, .quit].contains(InkScreen.key(InkRaw.read())) == false {}
        }
        CommandContext.writeStdout(InkCursor.clearLine + InkCursor.up(1))
    }
}
