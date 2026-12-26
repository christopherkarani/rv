import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVMCP
import RVPolicy
import RVSecrets
import RVTheme

/// Bare `rv mcp`. A person at a terminal gets the glance (`MCPGlance`);
/// pipes, scripts, CI, `--json`/`--robot` and `rv mcp list` get exactly
/// the list bare `rv mcp` always printed. `MCPList` stays the default
/// subcommand, so parsing, usage and every error text are unchanged.
enum MCPGlanceRun {
    /// The glance is for a person at a terminal: stdin and stdout are a
    /// TTY, not CI, and no `--json`/`--robot`. Everything else keeps the
    /// list, byte for byte.
    static func showsGlance(tty: TTYCapability, explicitRobot: Bool) -> Bool {
        explicitRobot == false && allowsInteractiveAllowOnce(tty)
    }

    /// True when the words after `mcp` name `list` itself, not only its
    /// default: `rv mcp list` is always the list. A `--project` value is
    /// a directory, never the verb.
    static func namesList(_ arguments: [String]) -> Bool {
        guard let mcp = arguments.firstIndex(of: CommandVocabulary.Command.mcp.rawValue) else { return false }
        var words = arguments[(mcp + 1)...].makeIterator()
        while let word = words.next() {
            if word == "--project" {
                _ = words.next()
            } else if word == "list" {
                return true
            }
        }
        return false
    }

    /// Prints the glance and returns true for bare `rv mcp` at a person's
    /// terminal; returns false, having printed nothing, everywhere else.
    static func runIfBare(
        project: String?, format: FormatFlags, arguments: [String] = Array(CommandLine.arguments.dropFirst())
    ) async throws -> Bool {
        let ctx = CommandContext.current(command: "mcp", format: format)
        guard showsGlance(tty: ctx.tty, explicitRobot: ctx.explicitRobot), namesList(arguments) == false else {
            return false
        }
        let home = try ctx.requireHome()
        let environment = MCPEnvironment.live(home: home)
        let folder = MCPRun.projectURL(project), executable = MCPExecutable.currentPath()
        switch gather(environment, project: folder, rvExecutable: executable) {
        case .failure(let failure):
            try ctx.failError("\(failure.message)")
        case .success(let input):
            let screen = ProtectScreen(ctx: ctx)
            let gate = KeysGate.decide(
                interactive: KeysTerminal.current().isInteractive(),
                agents: AgentHostMarkers.callingHosts(in: CLIProcess.environment()), ci: ctx.tty.ci)
            // At the person's own terminal the list stays open; else it prints.
            if gate == .open, screen.animate, InkPicker.available(environment: CLIProcess.environment()) {
                let code = await MCPOpen.run(
                    input, home: home, environment: environment, project: folder, rvExecutable: executable, screen: screen)
                if code != 0 { throw ExitCode(code) }
                return true
            }
            var steps = screen.steps()
            for line in MCPGlance.lines(
                MCPGlance.glance(input, home: environment.home), ink: screen.ink, width: screen.width)
            { steps.row(line) }
        }
        return true
    }

    /// Reads what the glance shows: the same report `rv mcp list` builds,
    /// mcp.json's servers, serve's refusal for each one, a week of logged
    /// calls and what a running gateway last saw. Starts nothing.
    static func gather(
        _ environment: MCPEnvironment, project: URL?, rvExecutable: String, now: Date = Date()
    ) -> Result<MCPGlance.Input, CommandFailure> {
        let bound: MCPRun.MCPBoundConfiguration
        switch MCPRun.boundConfiguration(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): bound = loaded
        }
        let configuration = bound.configuration
        let directory = environment.configDirectory
        let mcpJSON = MCPConfiguration.fileURL(configDirectory: directory).path
        let report = MCPRun.report(
            environment, project: project, configuration: configuration, rvExecutable: rvExecutable)
        let secrets = try? SecretsConfiguration.load(configDirectory: directory).get()
        var refusals: [String: MCPServeRefusal.Cause] = [:]
        for server in configuration.servers {
            refusals[server.name] = MCPServeRefusal.cause(
                serving: server.name, configuration: configuration, integrity: bound.integrity, secrets: secrets)
        }
        var waiting: [String: Int] = [:]
        // A look, never the locked read: a glance writes nothing.
        for request in environment.approvals.peekPending() { waiting[request.server, default: 0] += 1 }
        let health = MCPHealthFile(configDirectory: directory).load()
        return .success(MCPGlance.Input(
            rows: report.rows,
            servers: configuration.servers,
            blocked: Set(configuration.servers.map(\.name).filter(configuration.isBlocked)),
            refusals: refusals,
            health: health,
            activity: activity(directory, now: now),
            switches: MCPSwitches.load(configDirectory: directory) ?? MCPSwitches(),
            signedIn: Set(health.filter { $0.value == .signedOut }.keys.filter(environment.oauthTokens.holds)),
            changedTools: MCPAcceptedTools(configDirectory: directory).contents().newer.mapValues(\.count),
            waiting: waiting,
            // Host files rv could not read; mcp.json's own problems already
            // show as serve's refusal.
            problems: report.problems.filter { $0.path != mcpJSON }))
    }

    /// The last week's calls.
    static func activity(_ configDirectory: URL, now: Date) -> MCPActivity {
        MCPActivity.read(
            AuditLedger(configDirectory: configDirectory).events(
                AuditFilter(since: now.addingTimeInterval(-7 * 86_400), kinds: [AuditEventKind.mcpCall.rawValue])),
            now: now)
    }
}
