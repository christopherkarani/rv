import ArgumentParser
import Foundation
import RVDomain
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
    ) throws -> Bool {
        let ctx = CommandContext.current(command: "mcp", format: format)
        guard showsGlance(tty: ctx.tty, explicitRobot: ctx.explicitRobot), namesList(arguments) == false else {
            return false
        }
        let environment = MCPEnvironment.live(home: try ctx.requireHome())
        switch gather(environment, project: MCPRun.projectURL(project), rvExecutable: MCPExecutable.currentPath()) {
        case .failure(let failure):
            try ctx.failError("\(failure.message)")
        case .success(let input):
            let palette = ctx.appearance == .robot ? colorOffPalette : ctx.appearance.palette
            ctx.writeStdout(MCPGlance.text(MCPGlance.glance(input, home: environment.home), palette: palette,
                width: terminalColumns(isTerminal: CLIProcess.stdoutIsTTY())))
        }
        return true
    }

    /// Reads what the glance shows: the same report `rv mcp list` builds,
    /// mcp.json's servers, serve's refusal for each routed server, the
    /// verified tool pins and the waiting approvals. Starts nothing.
    static func gather(
        _ environment: MCPEnvironment, project: URL?, rvExecutable: String
    ) -> Result<MCPGlance.Input, CommandFailure> {
        let bound: MCPRun.MCPBoundConfiguration
        switch MCPRun.boundConfiguration(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): bound = loaded
        }
        let configuration = bound.configuration
        let mcpJSON = MCPConfiguration.fileURL(configDirectory: environment.configDirectory).path
        let report = MCPRun.report(
            environment, project: project, configuration: configuration, rvExecutable: rvExecutable)
        let secrets = try? SecretsConfiguration.load(configDirectory: environment.configDirectory).get()
        let routed = Set(report.rows.filter(MCPGlance.isRouted).compactMap(\.governedServer))
        var refusals: [String: MCPServeRefusal.Cause] = [:]
        for name in routed where configuration.server(named: name) != nil {
            refusals[name] = MCPServeRefusal.cause(
                serving: name, configuration: configuration, integrity: bound.integrity, secrets: secrets)
        }
        let pins = MCPToolPinStore(configDirectory: environment.configDirectory, signing: environment.approvalSigning)
            .pinning().pinning.pins
        var waiting: [String: Int] = [:]
        // A look, never the locked read: a glance writes nothing.
        for request in environment.approvals.peekPending() { waiting[request.server, default: 0] += 1 }
        return .success(MCPGlance.Input(
            rows: report.rows,
            servers: configuration.servers.map { server(
                $0, enforcement: configuration.sandboxEnforcement(for: $0, integrity: bound.integrity)) },
            refusals: refusals,
            pinnedTools: pins?.mapValues(\.count),
            waiting: waiting,
            // Host files rv could not read; mcp.json's own problems already
            // show on the server's row as serve's refusal.
            problems: report.problems.filter { $0.path != mcpJSON },
            keyStore: keyStore))
    }

    static func server(_ definition: MCPServerDefinition, enforcement: MCPSandboxEnforcement) -> MCPGlance.Server {
        let kind: MCPGlance.Server.Kind
        if definition.remote != nil {
            kind = .remote
        } else if definition.sandbox == nil {
            kind = .unsealed
        } else {
            kind = enforcement == .audit ? .auditing : .sealed
        }
        let usesKey = definition.secrets.isEmpty == false || definition.placeholders.isEmpty == false
            || definition.remote?.secretNames.isEmpty == false
        return MCPGlance.Server(name: definition.name, kind: kind, usesKey: usesKey)
    }

    /// `Keychain`, without the article the sentence form carries.
    static var keyStore: String {
        let name = SecretKeychain.storeName
        return name.hasPrefix("the ") ? String(name.dropFirst(4)) : name
    }
}
