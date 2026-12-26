import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVMCP
import RVPolicy

struct MCPImportCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "import",
        abstract: "Copy a host's MCP servers into mcp.json; literal credentials move into the Keychain (Linux: the Secret Service keyring).")

    @Option(help: "Host to import from: \(MCPHost.allCases.map(\.rawValue).joined(separator: ", ")).") var host: MCPHost
    @Option(name: .customLong("server"), help: "Only this server (repeatable).") var servers: [String] = []
    @Option(help: "Project directory for project-scoped configs. Default: current directory.") var project: String?
    @Flag(help: "Show what would change; write nothing.") var dryRun = false

    func run() async throws {
        let ctx = CommandContext.current(command: "mcp import", json: false, robot: false, plain: true, noColor: true)
        let environment = MCPEnvironment.live(home: try ctx.requireHome())
        switch await MCPRun.importServers(
            host: host, names: servers, project: MCPRun.projectURL(project), dryRun: dryRun,
            environment: environment, show: { ctx.writeStdout($0) })
        {
        case .failure(let failure): try ctx.failError("\(failure.message)")
        case .success(let text): ctx.writeStdout(text)
        }
    }
}

struct MCPOnboard: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "onboard",
        abstract: "Import a host's MCP servers and route the host through rv in one step.")

    @Option(help: "Host to onboard: \(MCPHost.allCases.map(\.rawValue).joined(separator: ", ")).") var host: MCPHost
    @Option(name: .customLong("server"), help: "Only this server (repeatable).") var servers: [String] = []
    @Option(help: "Project directory for project-scoped configs. Default: current directory.") var project: String?
    @Flag(help: "Show what would change; write nothing.") var dryRun = false
    @Option(help: "rv path the host should launch. Default: this rv.") var rvPath: String?

    func run() async throws {
        let ctx = CommandContext.current(command: "mcp onboard", json: false, robot: false, plain: true, noColor: true)
        let environment = MCPEnvironment.live(home: try ctx.requireHome())
        let path = rvPath ?? MCPRun.rvExecutablePath(environment: environment.processEnvironment)
        switch await MCPRun.onboard(
            host: host, names: servers, project: MCPRun.projectURL(project),
            dryRun: dryRun, rvPath: path, environment: environment, show: { ctx.writeStdout($0) })
        {
        case .failure(let failure): try ctx.failError("\(failure.message)")
        case .success(let text): ctx.writeStdout(text)
        }
    }
}

struct MCPSetupCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "setup",
        abstract: "Point a host's MCP servers at `rv mcp serve`; --undo restores them.")

    @Option(help: "Host to configure: \(MCPHost.allCases.map(\.rawValue).joined(separator: ", ")).") var host: MCPHost
    @Option(name: .customLong("server"), help: "Only this server (repeatable).") var servers: [String] = []
    @Option(help: "Project directory for project-scoped configs. Default: current directory.") var project: String?
    @Option(help: "rv path the host should launch. Default: this rv.") var rvPath: String?
    @Flag(help: "Restore the entries rv rewrote, when they are unchanged.") var undo = false

    func run() throws {
        let ctx = CommandContext.current(command: "mcp setup", json: false, robot: false, plain: true, noColor: true)
        let environment = MCPEnvironment.live(home: try ctx.requireHome())
        let path = rvPath ?? MCPRun.rvExecutablePath(environment: environment.processEnvironment)
        switch MCPRun.setup(
            host: host, names: servers, project: MCPRun.projectURL(project), undo: undo, rvPath: path,
            environment: environment)
        {
        case .failure(let failure): try ctx.failError("\(failure.message)")
        case .success(let text): ctx.writeStdout(text)
        }
    }
}
