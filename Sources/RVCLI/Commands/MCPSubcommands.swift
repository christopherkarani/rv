#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import ArgumentParser
import Foundation
import RVDomain
import RVFileStore
import RVHistory
import RVIsolation
import RVMCP
import RVPolicy
import RVSecrets
import RVTheme
import Synchronization

struct MCP: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Find, review, and govern the MCP servers your agents use.",
        subcommands: [
            MCPList.self, MCPCheck.self, MCPAdd.self, MCPFix.self, MCPRemove.self, MCPImportCommand.self, MCPSetupCommand.self,
            MCPOnboard.self, MCPServe.self,
            MCPPending.self, MCPApprove.self, MCPDeny.self, MCPTrust.self, MCPConnect.self, MCPCustodian.self,
        ],
        defaultSubcommand: MCPList.self
    )
}

struct MCPList: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list", abstract: "List MCP servers from every host config, with rv's review status.")

    @Argument(help: "One server: its own page, or `off [app]`, `on [app]`, `changes`.") var words: [String] = []
    @Option(help: "Project directory for project-scoped configs. Default: current directory.") var project: String?
    @OptionGroup var format: FormatFlags

    func run() async throws {
        if words.isEmpty == false { return try MCPServerRun.run(words, format: format) }
        // Bare `rv mcp` (this is its default subcommand) on a person's
        // terminal is the glance; every other path is the list as before.
        if try await MCPGlanceRun.runIfBare(project: project, format: format) { return }
        try Self.list(project: project, format: format)
    }

    /// `rv mcp list`, and bare `rv mcp` wherever it is not the glance.
    static func list(project: String?, format: FormatFlags) throws {
        let ctx = CommandContext.current(command: "mcp list", format: format)
        let environment = MCPEnvironment.live(home: try ctx.requireHome())
        switch MCPRun.configuration(environment) {
        case .failure(let failure):
            try ctx.failError("\(failure.message)")
        case .success(let configuration):
            let report = MCPRun.report(
                environment, project: MCPRun.projectURL(project), configuration: configuration,
                rvExecutable: MCPExecutable.currentPath())
            let switches = MCPSwitches.load(configDirectory: environment.configDirectory) ?? MCPSwitches()
            let health = MCPHealthFile(configDirectory: environment.configDirectory).load()
            let servers = configuration.servers.map { server in
                let isOff = configuration.isBlocked(server.name) || switches.everyone.contains(server.name)
                let state = isOff ? "off" : report.integrityProblem != nil ? "waits" : health[server.name] == .signedOut ? "needs sign-in" : health[server.name] == .down ? "no answer" : "on"
                return (name: server.name, state: state, runs: server.remote.map { $0.url.host ?? "" } ?? MCPAdoption.shown(server))
            }
            ctx.writeStdout(
                ctx.explicitRobot
                    ? try RobotJSON.encode(report, options: .pretty)
                    : MCPRun.listText(
                        report, servers: servers, home: environment.home, ink: Ink(ctx.appearance.palette),
                        width: terminalColumns(isTerminal: CLIProcess.stdoutIsTTY())))
        }
    }
}

struct MCPCheck: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "check",
        abstract: "Exit 1 when any MCP server bypasses rv, is unreviewed, is blocked, or has no usable sandbox.")

    @Option(help: "Project directory for project-scoped configs. Default: current directory.") var project: String?
    @OptionGroup var format: FormatFlags

    func run() throws {
        let ctx = CommandContext.current(command: "mcp check", format: format)
        let environment = MCPEnvironment.live(home: try ctx.requireHome())
        switch MCPRun.configuration(environment) {
        case .failure(let failure):
            try ctx.failError("\(failure.message)")
        case .success(let configuration):
            let report = MCPRun.report(
                environment, project: MCPRun.projectURL(project), configuration: configuration,
                rvExecutable: MCPExecutable.currentPath())
            let text = ctx.explicitRobot
                ? try RobotJSON.encode(report, options: .pretty)
                : MCPReview.checkText(report, home: environment.home)
            if report.passes {
                ctx.writeStdout(text)
            } else {
                try ctx.emit(stdout: text, exitCode: 1)
            }
        }
    }
}

struct MCPPending: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pending", abstract: "List MCP tool calls waiting for your approval.")

    @OptionGroup var format: FormatFlags

    func run() throws {
        let ctx = CommandContext.current(command: "mcp pending", format: format)
        let environment = MCPEnvironment.live(home: try ctx.requireHome())
        let rows = MCPPendingRow.rows(environment.approvals)
        ctx.writeStdout(
            ctx.explicitRobot
                ? try RobotJSON.encode(rows, options: .pretty)
                : MCPReview.pendingText(rows, ownerAuthMethod: OwnerAuthWording.method))
    }
}

struct MCPApprove: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "approve", abstract: "Let one paused MCP tool call through, or always allow that tool.")

    @Argument(help: "Approval id from the tool error or `rv mcp pending`.") var id: String
    @Flag(help: "Add the tool to the server's allow list in mcp.json.") var always = false

    func run() async throws {
        let ctx = CommandContext.current(command: "mcp approve", json: false, robot: false, plain: true, noColor: true)
        let environment = MCPEnvironment.live(home: try ctx.requireHome())
        switch await MCPRun.approve(id: id, always: always, environment: environment) {
        case .failure(let failure): try ctx.failError("\(failure.message)")
        case .success(let text): ctx.writeStdout(text)
        }
    }
}

struct MCPDeny: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "deny", abstract: "Refuse a paused MCP tool call.")

    @Argument(help: "Approval id from `rv mcp pending`.") var id: String

    func run() throws {
        let ctx = CommandContext.current(command: "mcp deny", json: false, robot: false, plain: true, noColor: true)
        let environment = MCPEnvironment.live(home: try ctx.requireHome())
        guard let request = environment.approvals.remove(id: id) else {
            try ctx.failError("\(MCPReview.denyMissingIDMessage(id))")
        }
        ctx.writeStdout(MCPReview.deniedLine(server: request.server, tool: request.tool))
    }
}

struct MCPTrust: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "trust", abstract: "Accept mcp.json after an edit made outside rv (needs you present).")

    func run() async throws {
        let ctx = CommandContext.current(command: "mcp trust", json: false, robot: false, plain: true, noColor: true)
        let environment = MCPEnvironment.live(home: try ctx.requireHome())
        switch await MCPRun.trust(environment: environment, show: { ctx.writeStdout($0) }) {
        case .failure(let failure): try ctx.failError("\(failure.message)", exitCode: failure.exitCode)
        case .success(let text): ctx.writeStdout(text)
        }
    }
}

struct MCPConnect: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "connect", abstract: "Sign in to a remote MCP server with OAuth; rv keeps and refreshes the tokens.")

    @Argument(help: "Remote (url) server from mcp.json.") var server: String
    @Option(help: "OAuth client id, for servers without client registration.") var clientID: String?
    @Option(help: "Scopes to request (space-separated). Default: what the server asks for.") var scope: String?
    @Flag(help: "Print the sign-in URL without opening a browser.") var noBrowser = false
    @Flag(help: "Delete the tokens rv stored for this server.") var forget = false

    func run() throws {
        let ctx = CommandContext.current(command: "mcp connect", json: false, robot: false, plain: true, noColor: true)
        let home = try ctx.requireHome()
        let environment = MCPEnvironment.live(home: home)
        let name = server
        let openBrowser = noBrowser == false
        let flow = MCPOAuthFlow(present: { url in
            FileHandle.standardError.write(Data("> Open this URL to sign in to \(name):\n  \(url.absoluteString)\n".utf8))
            if openBrowser { MCPConnect.open(url) }
        })
        switch MCPRun.connect(
            server: server, clientID: clientID, scope: scope, forget: forget, resolver: .live(home: home.rawValue), flow: flow,
            environment: environment)
        {
        case .failure(let failure):
            guard let stop = failure.signIn else { try ctx.failError(failure.message) }
            try ctx.failError(stop.what, label: stop.label, commands: stop.commands, detail: stop.detail)
        case .success(let text): ctx.writeStdout(text)
        }
    }

    static func open(_ url: URL) {
        #if os(macOS)
        let opener = "/usr/bin/open"
        #else
        let opener = "/usr/bin/xdg-open"
        #endif
        guard FileManager.default.isExecutableFile(atPath: opener) else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: opener)
        process.arguments = [url.absoluteString]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }
}

extension MCPHost: ExpressibleByArgument {}
