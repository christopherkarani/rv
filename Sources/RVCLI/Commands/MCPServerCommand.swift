import ArgumentParser
import Foundation
import RVDomain
import RVMCP
import RVPolicy
import RVTheme

/// `rv mcp playwright`, `rv mcp playwright off codex`, `rv mcp playwright
/// changes`: the words after `rv mcp` when they name a server.
enum MCPServerRun {
    enum Ask: Equatable {
        case page
        case changes
        /// nil app: everyone.
        case turn(off: Bool, app: String?)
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
            try ctx.fail(ink.error("rv has no MCP server named \(MCPDisplayedText.field(typed))", commands: ["rv mcp"]))
        }
        guard let ask = ask(Array(words.dropFirst())) else {
            try ctx.fail(ink.error("rv doesn't know that one: " + usage(MCPDisplayedText.field(server.name)), commands: []))
        }
        switch ask {
        case .page: page(server, input, environment: environment, ctx: ctx)
        case .changes: try changes(server.name, environment: environment, ctx: ctx)
        case .turn(let off, let app): try turn(server.name, off: off, app: app, environment: environment, ctx: ctx)
        }
    }

    static func pageInput(_ server: MCPServerDefinition, _ input: MCPGlance.Input, tools: [String]) -> MCPServerPage.Input {
        var alone = input
        alone.servers = [server]
        alone.rows = []
        alone.problems = []
        let need = MCPGlance.glance(alone, home: URL(fileURLWithPath: "/")).needs.first
        return MCPServerPage.Input(
            server: server, activity: input.activity[server.name], need: need,
            offForEveryone: input.switches.everyone.contains(server.name), offFor: input.switches.appsOff(server.name), tools: tools)
    }

    private static func page(
        _ server: MCPServerDefinition, _ input: MCPGlance.Input, environment: MCPEnvironment, ctx: CommandContext
    ) {
        let tools = MCPAcceptedTools(configDirectory: environment.configDirectory).contents().accepted[server.name] ?? [:]
        let screen = ProtectScreen(ctx: ctx)
        var steps = screen.steps()
        for line in MCPServerPage.lines(pageInput(server, input, tools: Array(tools.keys)), ink: screen.ink, width: screen.width) {
            steps.row(line)
        }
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
