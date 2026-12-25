import ArgumentParser
import Foundation
import RVDomain
import RVMCP
import RVPolicy
import RVTheme

/// `rv mcp` at the owner's own terminal: the list that stays open, with one
/// server's page behind each row, as the approved page plays it
/// (https://claude.ai/artifact/V57GknEoLG5ZzuuUoxV7MM, 22 Dec 2026). A
/// server that is being called spins and says `now`. Piped, or run by an
/// agent, `rv mcp` prints instead.
enum MCPOpen {
    enum Action: Equatable, Sendable {
        case add
        case remove(String)
        case turn(String, off: Bool, app: String?)
        /// The words after `rv`, for a command with a screen of its own.
        case go([String])
        case leave
    }

    /// Where the person is, apart from the terminal, so tests drive it.
    struct State: Equatable {
        var at = 0
        /// The server whose page is open, and the command they are on.
        var page: String?
        var command = 0
        /// One line about what was just done.
        var note: String?

        mutating func apply(_ key: InkScreen.Key, servers: [String], commands: [MCPServerPage.Command]) -> Action? {
            if key != .other { note = nil }
            if let page {
                switch key {
                case .back: self.page = nil
                case .up where commands.isEmpty == false: command = (command + commands.count - 1) % commands.count
                case .down where commands.isEmpty == false: command = (command + 1) % commands.count
                case .enter:
                    guard commands.indices.contains(command) else { return nil }
                    switch commands[command].kind {
                    case .turn(let off, let app): return .turn(page, off: off, app: app)
                    case .remove: return .remove(page)
                    case .other:
                        let words = commands[command].command.split(separator: " ").map(String.init)
                        // `sudo rv …` is theirs to type.
                        guard words.first == "rv" else {
                            note = "Type that one yourself, once you're out of here."
                            return nil
                        }
                        return .go(Array(words.dropFirst()))
                    }
                case .letter("x"): return .remove(page)
                case .quit, .letter("q"): return .leave
                default: break
                }
                return nil
            }
            let here = servers.indices.contains(at) ? servers[at] : nil
            switch key {
            case .up where servers.isEmpty == false: at = (at + servers.count - 1) % servers.count
            case .down where servers.isEmpty == false: at = (at + 1) % servers.count
            case .enter: (page, command) = (here, 0)
            case .letter("a"): return .add
            case .letter("x"): return here.map(Action.remove)
            case .back, .quit, .letter("q"): return .leave
            default: break
            }
            return nil
        }

        /// Keeps the person on the server they were on once the list has
        /// changed under them.
        mutating func settle(from before: [String], to servers: [String]) {
            if before.indices.contains(at), let same = servers.firstIndex(of: before[at]) {
                at = same
            } else {
                at = max(0, min(at, servers.count - 1))
            }
            if let page, servers.contains(page) == false { self.page = nil }
        }
    }

    // MARK: Draw

    /// What the screen shows, read once, then again after every change.
    struct View {
        var input: MCPGlance.Input
        var glance: MCPGlance.Glance
        var home: URL
        /// Folders with a box open.
        var boxes: [String] = []

        init(_ input: MCPGlance.Input, home: URL, boxes: [String] = []) {
            (self.input, self.home, self.boxes) = (input, home, boxes)
            glance = MCPGlance.glance(input, home: home)
        }

        var servers: [String] { glance.servers.map(\.name) }
    }

    static let listKeys = "↑↓ move   ⏎ open   a add   x remove   esc done"
    static let pageKeys = "↑↓ move   ⏎ do it   esc back"

    static func frame(
        _ state: State, _ view: View, page: MCPServerPage.Input?, ink: Ink, width: Int, now: Date, beat: Int = 0,
        calendar: Calendar = .current
    ) -> InkScreen.Frame {
        let note = state.note.map { ["  " + $0, ""] } ?? []
        if let page {
            let body = MCPServerPage.body(page, ink: ink, width: width, now: now, calendar: calendar)
            let commands = MCPGlance.hints(MCPServerPage.commands(page).map { ($0.command, $0.about) }, ink).enumerated().map {
                $0.offset == state.command ? ink.picked("  " + $0.element, width: width) : "  " + $0.element
            }
            return .init(lines: body + commands + [""] + note + ["  " + ink.detail(pageKeys)], at: body.count + state.command)
        }
        let rows = MCPGlance.rows(view.glance, ink: ink, width: width, now: now, beat: beat, calendar: calendar)
        var lines = [MCPGlance.header(view.glance, ink: ink, width: width), ""]
        if rows.isEmpty {
            lines += ["  " + ink.detail("No servers yet. Copy one's setup, then press a."), ""]
        } else {
            lines += rows.enumerated().map { $0.offset == state.at ? ink.picked($0.element, width: width) : $0.element } + [""]
        }
        lines += MCPGlance.notes(view.glance, ink: ink, width: width) + note
        return .init(lines: lines + ["  " + ink.detail(listKeys)], at: rows.isEmpty ? nil : 2 + state.at)
    }

    /// What stays on screen once the person has left.
    static func left(_ state: State, _ view: View, ink: Ink, width: Int, now: Date, calendar: Calendar = .current) -> [String] {
        let rows = MCPGlance.rows(view.glance, ink: ink, width: width, now: now, calendar: calendar)
        return [MCPGlance.header(view.glance, ink: ink, width: width), ""] + (rows.isEmpty ? [] : rows + [""])
            + MCPGlance.notes(view.glance, ink: ink, width: width) + [MCPGlance.ending(view.glance, at: state.at, ink: ink)]
    }

    // MARK: Run

    /// Tenths of a second between two frames of the mark that turns.
    private static let tick: UInt8 = 1
    /// Looks at the log and at what the gateways saw once a second.
    private static let beatsPerLook = 10

    static func run(
        _ first: MCPGlance.Input, home: HomeDirectory, environment: MCPEnvironment, project: URL?, rvExecutable: String,
        screen: ProtectScreen
    ) async -> Int32 {
        let ink = screen.ink, width = screen.width, directory = environment.configDirectory
        func read() -> View? {
            guard case .success(let input) = MCPGlanceRun.gather(environment, project: project, rvExecutable: rvExecutable) else { return nil }
            return View(input, home: environment.home, boxes: MCPAddServerRun.openBoxes(home))
        }
        var view = View(first, home: environment.home, boxes: MCPAddServerRun.openBoxes(home))
        var state = State(), beat = 0
        var feed = MCPActivityFeed(configDirectory: directory)
        var open = InkScreen(columns: terminalColumns(isTerminal: true), rows: terminalRows(isTerminal: true))
        // One read of the open server's page, kept until something changes.
        var page: MCPServerPage.Input?
        func turnPage() {
            page = state.page.flatMap { name in view.input.servers.first { $0.name == name } }
                .map { MCPServerRun.pageInput($0, view.input, environment: environment, boxes: view.boxes) }
        }
        func look() {
            var input = view.input
            input.activity = feed.look(now: Date())
            input.health = MCPHealthFile(configDirectory: directory).load()
            input.switches = MCPSwitches.load(configDirectory: directory) ?? input.switches
            guard input.activity != view.input.activity || input.health != view.input.health || input.switches != view.input.switches
            else { return }
            let before = view.servers
            view = View(input, home: environment.home, boxes: view.boxes)
            state.settle(from: before, to: view.servers)
            turnPage()
        }
        while true {
            let action = open.run(
                tick: tick,
                frame: {
                    beat += 1
                    if beat % beatsPerLook == 0 { look() }
                    return frame(state, view, page: page, ink: ink, width: width, now: Date(), beat: beat)
                },
                apply: { key in
                    let was = state.page
                    let action = state.apply(key, servers: view.servers, commands: page.map(MCPServerPage.commands) ?? [])
                    if state.page != was { turnPage() }
                    return action
                }) ?? .leave
            var code: Int32 = 0
            switch action {
            case .leave:
                open.draw(.init(lines: left(state, view, ink: ink, width: width, now: Date())))
                return 0
            case .turn(let name, let off, let app):
                state.note = turn(name, off: off, app: app, directory: directory, ink: ink)
                look()
                turnPage()
                state.command = 0
                continue
            case .remove(let name):
                open.erase()
                code = await go(["mcp", "remove", name])
            case .go(let words):
                open.erase()
                code = await go(words)
            case .add:
                open.erase()
                CommandContext.writeStdout(ink.header("mcp add", width: width) + "\n\n")
                let field = InkField(ink: ink, question: "Which one?", hint: "a name like linear, or ⏎ if you copied its setup", column: 12)
                guard let name = field.ask() else {
                    // The header, the blank line and the question go again.
                    CommandContext.writeStdout(InkCursor.erase(rows: 3))
                    continue
                }
                code = await go(["mcp", "add"] + (name.isEmpty ? [] : [name]))
            }
            // Ctrl-C leaves rv, not just the question it was asking.
            if code == 130 { return code }
            back()
            guard let after = read() else { return 1 }
            let before = view.servers
            view = after
            state.settle(from: before, to: after.servers)
            state.command = 0
            turnPage()
        }
    }

    /// The switch, and the one line that says what it did.
    private static func turn(_ name: String, off: Bool, app: String?, directory: URL, ink: Ink) -> String {
        guard MCPSwitches.update(configDirectory: directory, { $0.set(name, off: off, for: app) }) else {
            return "\(ink.stopped) rv couldn't save that, so nothing changed"
        }
        let still = MCPSwitches.load(configDirectory: directory) ?? MCPSwitches()
        return MCPServerRun.turnedLines(name, off: off, app: app, still: still, ink: ink)[0]
    }

    /// Runs an rv command here, with its own screen, as if it were typed.
    private static func go(_ words: [String]) async -> Int32 {
        do {
            var command = try RV.parseAsRoot(words)
            if var command = command as? any AsyncParsableCommand { try await command.run() } else { try command.run() }
            return 0
        } catch let code as ExitCode {
            return code.rawValue
        } catch {
            CommandContext.writeStderr(RV.fullMessage(for: error) + "\n")
            return 1
        }
    }

    /// `⏎ back to your servers`: what was just done stays until it is read.
    private static func back() {
        CommandContext.writeStdout("\n  ⏎ back to your servers")
        InkRaw.hold(.untilAKey) {
            while [.enter, .back, .quit].contains(InkScreen.key(InkRaw.read())) == false {}
        }
        CommandContext.writeStdout(InkCursor.clearLine)
    }
}
