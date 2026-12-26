import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVMCP
import RVPolicy
import RVSecrets
import RVTheme

/// `rv mcp playwright`, `rv mcp playwright off codex`, `rv mcp playwright
/// changes`: the words after `rv mcp` when they name a server.
enum MCPServerRun {
    enum Ask: Equatable {
        case page
        case changes
        /// nil app: everyone.
        case turn(off: Bool, app: String?)
        /// `on box`, `off box`: this folder's box, for a server that
        /// controls this Mac and so starts off there.
        case box(off: Bool)
    }

    /// What the words after the server's name ask for; nil when they are
    /// not a request this page knows.
    static func ask(_ words: [String]) -> Ask? {
        guard let verb = words.first?.lowercased() else { return .page }
        let rest = Array(words.dropFirst())
        switch verb {
        case "changes" where rest.isEmpty: return .changes
        case "on", "off":
            guard rest.isEmpty == false else { return .turn(off: verb == "off", app: nil) }
            if ["box", "boxes"].contains(rest.joined(separator: " ").lowercased()) { return .box(off: verb == "off") }
            return MCPAppWord.find(rest).map { .turn(off: verb == "off", app: $0) }
        default: return nil
        }
    }

    static func usage(_ server: String) -> String {
        "try `rv mcp \(server)`, `rv mcp \(server) off codex`, `rv mcp \(server) on` or `rv mcp \(server) changes`"
    }

    static func run(_ words: [String], format: FormatFlags) throws {
        let ctx = CommandContext.current(command: "mcp", format: format)
        let environment = MCPEnvironment.live(home: try ctx.requireHome())
        let input: MCPGlance.Input
        switch MCPGlanceRun.gather(environment, project: nil, rvExecutable: MCPExecutable.currentPath()) {
        case .failure(let failure): try ctx.failError("\(failure.message)")
        case .success(let gathered): input = gathered
        }
        let typed = words[0]
        let ink = ProtectScreen(ctx: ctx).ink
        guard let server = input.servers.first(where: { $0.name == typed || $0.name.lowercased() == typed.lowercased() }) else {
            let near = UnknownCommand.suggestion(for: typed, among: input.servers.map(\.name))
            let failure = near.map { MCPRemoveServerRun.unknown(typed, meant: $0, ink: ink) } ?? MCPRemoveServerRun.unknown(typed, ink: ink)
            try ctx.fail(failure.message + "\n", exitCode: failure.exitCode)
        }
        guard let ask = ask(Array(words.dropFirst())) else {
            try ctx.fail(ink.error("rv doesn't know that one: " + usage(MCPDisplayedText.field(server.name)), commands: []))
        }
        switch ask {
        case .page: try page(server, input, environment: environment, ctx: ctx)
        case .changes: try changes(server.name, environment: environment, ctx: ctx)
        case .turn(let off, let app): try turn(server.name, off: off, app: app, environment: environment, ctx: ctx)
        case .box(let off): try turnInBox(server, off: off, environment: environment, ctx: ctx)
        }
    }

    static func pageInput(_ server: MCPServerDefinition, _ input: MCPGlance.Input, tools: [String]) -> MCPServerPage.Input {
        let isBlocked = input.blocked.contains(server.name), trouble = isBlocked ? nil : MCPGlance.need(server, input)
        var page = MCPServerPage.Input(
            server: server, activity: input.activity[server.name], need: trouble?.need,
            offForEveryone: isBlocked || input.switches.everyone.contains(server.name), offFor: input.switches.appsOff(server.name),
            tools: tools)
        page.works = trouble?.works ?? true
        let off = Set(page.offFor)
        page.apps = MCPServerFacts.apps(input.rows, serving: server.name).filter { off.contains(MCPAddServerText.word($0)) == false }
        page.keys = MCPServerFacts.keys(server).map { KeysBoard.field($0.title) }
        return page
    }

    /// The page's facts that take a look at this Mac: the tools rv last
    /// saw, the sign-in rv holds, the boxes open now.
    static func pageInput(
        _ server: MCPServerDefinition, _ input: MCPGlance.Input, environment: MCPEnvironment, boxes: [String]
    ) -> MCPServerPage.Input {
        let tools = MCPAcceptedTools(configDirectory: environment.configDirectory).contents().accepted[server.name] ?? [:]
        var page = pageInput(server, input, tools: Array(tools.keys))
        page.boxes = boxes
        page.home = environment.home
        // Known only once it was asked or signed in to: a server that
        // answers without a sign-in has none to miss.
        if environment.oauthTokens.holds(server.name) {
            page.signedIn = true
        } else if input.health[server.name] == .signedOut {
            page.signedIn = false
        }
        return page
    }

    private static func page(
        _ server: MCPServerDefinition, _ input: MCPGlance.Input, environment: MCPEnvironment, ctx: CommandContext
    ) throws {
        let screen = ProtectScreen(ctx: ctx)
        var steps = screen.steps()
        let page = pageInput(server, input, environment: environment, boxes: MCPAddServerRun.openBoxes(try ctx.requireHome()))
        for line in MCPServerPage.lines(page, ink: screen.ink, width: screen.width) { steps.row(line) }
    }

    private static func changes(_ server: String, environment: MCPEnvironment, ctx: CommandContext) throws {
        let store = MCPAcceptedTools(configDirectory: environment.configDirectory)
        let contents = store.contents()
        let screen = ProtectScreen(ctx: ctx)
        var steps = screen.steps()
        for line in MCPServerPage.changeLines(server, contents: contents, ink: screen.ink, width: screen.width) { steps.row(line) }
        // Only the person at a terminal can take new wording.
        guard contents.newer[server]?.isEmpty == false, environment.hasTerminal(), CLIProcess.stdoutIsTTY() else { return }
        let name = MCPGlance.shownName(server)
        switch InkChoice(ink: screen.ink, question: "Take the new version?", answers: ["Yes", "keep the old one"]).ask() {
        case 0:
            guard store.takeNewer(server: server) else {
                try ctx.fail(screen.ink.error("rv couldn't save that, so agents keep the old wording", commands: []))
            }
            steps.margin = "  "
            steps.finish { _ in .done("Agents read the new wording of \(name) from now on") }
        default: steps.line("  " + screen.ink.detail("Kept. Nothing changed."))
        }
    }

    private static func turn(
        _ server: String, off: Bool, app: String?, environment: MCPEnvironment, ctx: CommandContext
    ) throws {
        // Which servers an agent has is the person's to say.
        guard environment.hasTerminal() else {
            let failure = MCPRun.needsTerminal("\(server) \(off ? "off" : "on")", "nothing changed")
            try ctx.fail(MCPAdoptRun.paint(failure.message + "\n", fd: STDERR_FILENO), exitCode: failure.exitCode)
        }
        let screen = ProtectScreen(ctx: ctx)
        guard MCPSwitches.update(configDirectory: environment.configDirectory, { $0.set(server, off: off, for: app) }) else {
            try ctx.fail(screen.ink.error("rv couldn't save that, so nothing changed", commands: ["rv doctor"]))
        }
        var steps = screen.steps()
        for line in turnedLines(
            server, off: off, app: app, still: MCPSwitches.load(configDirectory: environment.configDirectory) ?? MCPSwitches(),
            ink: screen.ink)
        { steps.line(line) }
    }

    /// `rv mcp open-computer-use on box`: only this folder's box, and only
    /// the person at a terminal.
    private static func turnInBox(
        _ server: MCPServerDefinition, off: Bool, environment: MCPEnvironment, ctx: CommandContext
    ) throws {
        let name = MCPGlance.shownName(server.name)
        let screen = ProtectScreen(ctx: ctx)
        if BoxMCPReach.inBoxBrowser(arguments: server.args) != nil {
            try ctx.fail(screen.ink.error(
                "\(name) opens the box's own browser there, never your Mac's", label: "See that browser", commands: ["rv browser"]))
        }
        guard server.drivesMac else {
            try ctx.fail(screen.ink.error(
                "\(name) is in every box already", label: "Take it from every agent", commands: ["rv mcp \(name) off"]))
        }
        guard environment.hasTerminal() else {
            let failure = MCPRun.needsTerminal("\(server.name) \(off ? "off" : "on") box", "nothing changed")
            try ctx.fail(MCPAdoptRun.paint(failure.message + "\n", fd: STDERR_FILENO), exitCode: failure.exitCode)
        }
        guard let folder = boxFolder(home: environment.home.path) else {
            try ctx.fail(screen.ink.error("This folder can't have a box, so go to your project's folder first", commands: []))
        }
        guard MCPSwitches.update(configDirectory: environment.configDirectory, { $0.set(server.name, on: off == false, inBoxOf: folder) })
        else { try ctx.fail(screen.ink.error("rv couldn't save that, so nothing changed", commands: ["rv doctor"])) }
        var steps = screen.steps()
        let shown = DisplayedText.field(BoxPlan.displayPath(folder, home: BoxRun.canonical(environment.home.path)))
        for line in boxLines(name, off: off, folder: shown, ink: screen.ink) { steps.line(line) }
    }

    /// The project whose box `rv claude` would open from here.
    private static func boxFolder(home: String) -> String? {
        guard let directory = BoxRun.workingDirectory(
            current: FileManager.default.currentDirectoryPath, shellPWD: CLIProcess.environment()["PWD"], resolve: BoxRun.canonical),
            case .success(let root) = BoxPlan.projectRoot(
                from: directory, home: BoxRun.canonical(home),
                hasGitEntry: { FileManager.default.fileExists(atPath: $0 + "/.git") })
        else { return nil }
        return root
    }

    /// `✓ open-computer-use is on for the box in ~/code/shop`, and what it can do there.
    static func boxLines(_ name: String, off: Bool, folder: String, ink: Ink) -> [String] {
        let when = "  \(ink.detail("from its next start"))"
        guard off == false else { return ["\(ink.done) \(ink.name(name)) is off for the box in \(folder)\(when)"] }
        return [
            "\(ink.done) \(ink.name(name)) is on for the box in \(folder)\(when)",
            "  " + ink.detail("agents in that box can click and type on this Mac"),
            "  " + MCPGlance.hint("rv mcp \(name) off box", "take it back", ink),
        ]
    }

    /// `✓ playwright is off for codex`, and what that leaves.
    static func turnedLines(_ server: String, off: Bool, app: String?, still: MCPSwitches, ink: Ink) -> [String] {
        let name = MCPGlance.shownName(server)
        var lines = ["\(ink.done) \(ink.name(name)) is \(off ? "off" : "on") for \(app ?? "everyone")  \(ink.detail("no restart"))"]
        if off == false, let app, still.everyone.contains(server) {
            lines[0] = "\(ink.watched) \(ink.name(name)) is off for everyone, so \(app) doesn't have it either"
            lines.append("  \(ink.hintMark) \(ink.command("rv mcp \(name) on"))")
        } else if off {
            lines.append("  " + MCPGlance.hint("rv mcp \(name) on" + (app.map { " \($0)" } ?? ""), "bring it back", ink))
        }
        return lines
    }
}
