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
import Synchronization


struct MCP: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Find, review, and govern the MCP servers your agents use.",
        subcommands: [
            MCPList.self, MCPCheck.self, MCPAdd.self, MCPRemove.self, MCPImportCommand.self, MCPSetupCommand.self,
            MCPOnboard.self, MCPServe.self,
            MCPPending.self, MCPApprove.self, MCPDeny.self, MCPTrust.self, MCPConnect.self, MCPCustodian.self,
        ],
        defaultSubcommand: MCPList.self
    )
}

struct MCPList: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list", abstract: "List MCP servers from every host config, with rv's review status.")

    @Option(help: "Project directory for project-scoped configs. Default: current directory.") var project: String?
    @OptionGroup var format: FormatFlags

    func run() throws {
        // Bare `rv mcp` (this is its default subcommand) on a person's
        // terminal is the glance; every other path is the list as before.
        if try MCPGlanceRun.runIfBare(project: project, format: format) { return }
        try Self.list(project: project, format: format)
    }

    /// `rv mcp list`, and bare `rv mcp` wherever it is not the glance.
    static func list(project: String?, format: FormatFlags) throws {
        let ctx = CommandContext.current(command: "mcp list", format: format)
        let environment = MCPEnvironment.live(home: try ctx.requireHome())
        switch MCPRun.configuration(environment) {
        case .failure(let failure):
            try ctx.fail("rv mcp list: \(failure.message)\n")
        case .success(let configuration):
            let report = MCPRun.report(
                environment, project: MCPRun.projectURL(project), configuration: configuration,
                rvExecutable: MCPExecutable.currentPath())
            ctx.writeStdout(
                ctx.explicitRobot
                    ? try RobotJSON.encode(report, options: .pretty)
                    : MCPRun.listText(report, home: environment.home))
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
            try ctx.fail("rv mcp check: \(failure.message)\n")
        case .success(let configuration):
            let report = MCPRun.report(
                environment, project: MCPRun.projectURL(project), configuration: configuration,
                rvExecutable: MCPExecutable.currentPath())
            let text = ctx.explicitRobot
                ? try RobotJSON.encode(report, options: .pretty)
                : MCPRun.checkText(report, home: environment.home)
            if report.passes {
                ctx.writeStdout(text)
            } else {
                try ctx.emit(stdout: text, exitCode: 1)
            }
        }
    }
}

struct MCPServe: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "serve",
        abstract: "Run approved MCP servers behind rv's policy gateway (stdio; hosts launch this).")

    @Option(name: .customLong("server"), help: "Server from mcp.json to serve (repeatable). Default: all.")
    var servers: [String] = []

    func run() throws {
        let ctx = CommandContext.current(command: "mcp serve", json: false, robot: false, plain: true, noColor: true)
        let home = try ctx.requireHome()
        let environment = MCPEnvironment.live(home: home)
        do {
            try serve(home: home, environment: environment)
        } catch let refusal as MCPServeRefusal {
            try Self.refuse(refusal, ctx: ctx)
        }
    }

    private func serve(home: HomeDirectory, environment: MCPEnvironment) throws {
        var names = servers
        func fail(_ cause: MCPServeRefusal.Cause, _ message: String) throws -> Never {
            throw MCPServeRefusal(servers: names, cause: cause, log: message)
        }
        let bound: MCPRun.MCPBoundConfiguration
        switch MCPRun.boundConfiguration(environment) {
        case .failure(let failure): try fail(.configurationUnusable, failure.message)
        case .success(let loaded): bound = loaded
        }
        let configuration = bound.configuration
        var seen = Set<String>()
        names = (servers.isEmpty ? configuration.servers.map(\.name) : servers).filter { seen.insert($0).inserted }
        guard names.isEmpty == false else { try fail(.noServers, "mcp.json defines no servers; see `rv mcp import`") }
        let secrets: SecretsConfiguration
        switch SecretsConfiguration.load(configDirectory: environment.configDirectory) {
        case .failure(let error): try fail(.secretsUnusable, error.message)
        case .success(let loaded): secrets = loaded
        }
        // A signal ends serve through its normal shutdown: from before
        // planning, whose capability probe holds a stopped child, until the
        // last group is reaped. Every server runs in a process group of its
        // own, which a terminal's or a host's signal no longer reaches, so
        // every serve catches them. A second signal kills what is left at
        // once. A signal while planning ends serve at once, however long a
        // secret provider holds the plan: no server runs yet, the proxies
        // planning started are stopped, and its leases end with the broker.
        let signals = MCPShutdownSignals(MCPShutdownSignals.handled, catching: true)
        defer { signals.cancel() }
        guard signals.installed else {
            try fail(
                .signalsUnavailable,
                "rv cannot catch SIGINT, SIGTERM and SIGHUP here, so a signal would leave every MCP server running; "
                    + "not serving")
        }
        // Its gateway serves only the servers that list `placeholders`, each
        // lease bound to that server's process group; it stops with serve.
        let placeholderBroker = SecretPlaceholderBroker(
            configDirectory: environment.configDirectory, resolver: .live(home: home.rawValue))
        defer { placeholderBroker.stop() }
        // Relaunches are planned from this plan, which only
        // `upstreamLaunches` makes: from the configuration it verified for
        // these launches, never the read above.
        // One enforcement answer and one audit-pass budget for the life of
        // serve: a relaunch must neither drop audit mode nor reset the budget.
        let sandboxEnforcement = MCPRun.serveEnforcement(bound)
        let auditPasses = DenialAudit.observed(configDirectory: environment.configDirectory)
        let plan: MCPServePlan
        let outcome = signals.plan {
            MCPRun.upstreamPlan(
                names: names, configuration: configuration, environment: environment, secrets: secrets,
                resolver: .live(home: home.rawValue),
                sandbox: MCPSandbox.apply(
                    configDirectory: environment.configDirectory, home: environment.home,
                    denied: DenialAudit.forwarder(configDirectory: environment.configDirectory),
                    enforcement: sandboxEnforcement, audited: auditPasses),
                placeholders: .broker(placeholderBroker))
        }
        guard let outcome, signals.first == nil else {
            MCPSandbox.stopProxies()
            throw ExitCode(128 + (signals.first ?? SIGTERM))
        }
        switch outcome {
        case .failure(let refusal): throw refusal
        case .success(let result): plan = result
        }
        let planned = plan.launches
        if let refusal = Self.nothingStarts(planned.map { $0.1 }, configuration: plan.configuration, servers: names) {
            MCPSandbox.stopProxies()
            throw refusal
        }
        let configDirectory = environment.configDirectory
        // As `MCPGatewayRuntime.run` does, before the pin-store and
        // host-check lines below. Lines through the gateway's stderr writer
        // no longer need it (a closed stderr fails their write whatever the
        // disposition, during planning too); anything else serve writes
        // does. Not before planning: a child it starts with raw
        // `posix_spawn` (unlike Foundation `Process`) would inherit it.
        // Upstreams are spawned later, by `run`, as before.
        signal(SIGPIPE, SIG_IGN)
        let log: @Sendable (String) -> Void = { message in
            MCPGatewayRuntime.writeStderrLine("rv mcp: \(message)\n")
        }
        // Read and verified once, beside the mcp.json check above. An
        // unreadable or unverifiable store pins nothing: every tool asks.
        // Each server in mcp.json gets an equal share of the review queue.
        var pinStore = MCPToolPinStore(configDirectory: configDirectory, signing: environment.approvalSigning)
        pinStore.configuredServers = configuration.servers.count
        let (pinning, pinFailure) = pinStore.pinning()
        if pinFailure == .unprotected {
            log("\(MCPToolPinStore.LoadFailure.unprotected.reason); every MCP tool asks")
        } else if let pinFailure {
            log("\(pinFailure.reason); every MCP tool asks until `rv mcp trust`")
            MCPRun.auditOrLog(
                AuditEvent(
                    time: Date(), kind: .mcpToolChanged, decision: .failed, subject: MCPToolPinStore.fileName,
                    reason: pinFailure.reason, source: "mcp-gateway", detail: ["status": "unverified"]),
                configDirectory: configDirectory)
        }
        // Warns only, on stderr and in one event; waits at most
        // `hostCheckTimeout` for the check and its audit append together,
        // and never stops serving.
        MCPRun.checkHostsBeforeServing(
            environment, configuration: configuration, project: MCPRun.projectURL(nil), log: log)
        let core = MCPRun.serveCore(
            configuration: configuration, upstreams: planned.map { $0.0 }, environment: environment, pinning: pinning)
        let runtime = MCPGatewayRuntime(
            core: core,
            connections: planned.map { $0.1 },
            oauthStore: environment.oauthTokens,
            relaunch: MCPRun.relaunch(
                plan: plan, environment: environment, secrets: secrets,
                resolver: .live(home: home.rawValue), placeholders: .broker(placeholderBroker),
                sandbox: {
                    MCPSandbox.apply(
                        configDirectory: environment.configDirectory, home: environment.home,
                        denied: DenialAudit.forwarder(configDirectory: environment.configDirectory),
                        enforcement: sandboxEnforcement, audited: auditPasses)
                }),
            audit: { MCPRun.auditRecord($0, configDirectory: configDirectory) },
            event: { MCPRun.auditOrLog($0, configDirectory: configDirectory) },
            log: log,
            notice: { MCPPersonTerminal.post($0) },
            placeholdersBound: { server, definitions in
                for line in MCPRun.placeholderBindingLog(server: server, definitions: definitions) { log(line) }
            })
        // Heard since planning: nothing was spawned, and the leases end with
        // the broker. Exits as a signal-killed serve would report it.
        if let number = signals.first {
            MCPSandbox.stopProxies()
            throw ExitCode(128 + number)
        }
        let code = signals.serve(runtime)
        MCPSandbox.stopProxies()
        if let code { throw ExitCode(code) }
    }

    /// How serve exits once the runtime returns: as killed by a signal it
    /// heard, 1 when the client stopped reading (the runtime said why on
    /// stderr), otherwise successfully (nil).
    static func exitCode(_ ending: MCPGatewayRuntime.Ending, signal: Int32?) -> Int32? {
        MCPShutdownSignals.exitCode(ending, signal: signal)
    }
}

struct MCPPending: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pending", abstract: "List MCP tool calls waiting for your approval.")

    @OptionGroup var format: FormatFlags

    func run() throws {
        let ctx = CommandContext.current(command: "mcp pending", format: format)
        let environment = MCPEnvironment.live(home: try ctx.requireHome())
        let rows = MCPRun.pendingRows(environment.approvals)
        ctx.writeStdout(
            ctx.explicitRobot
                ? try RobotJSON.encode(rows, options: .pretty)
                : MCPRun.pendingText(rows))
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
        case .failure(let failure): try ctx.fail("rv mcp approve: \(failure.message)\n")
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
            try ctx.fail("rv mcp deny: \(MCPRun.denyMissingIDMessage(id))\n")
        }
        ctx.writeStdout(MCPRun.deniedLine(server: request.server, tool: request.tool))
    }
}

struct MCPTrust: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "trust", abstract: "Accept mcp.json after an edit made outside rv (needs you present).")

    func run() async throws {
        let ctx = CommandContext.current(command: "mcp trust", json: false, robot: false, plain: true, noColor: true)
        let environment = MCPEnvironment.live(home: try ctx.requireHome())
        switch await MCPRun.trust(environment: environment, show: { ctx.writeStdout($0) }) {
        case .failure(let failure): try ctx.fail("rv mcp trust: \(failure.message)\n", exitCode: failure.exitCode)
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
            FileHandle.standardError.write(Data("rv: open this URL to sign in to \(name):\n  \(url.absoluteString)\n".utf8))
            if openBrowser { MCPConnect.open(url) }
        })
        switch MCPRun.connect(
            server: server, clientID: clientID, scope: scope, forget: forget, resolver: .live(home: home.rawValue), flow: flow,
            environment: environment)
        {
        case .failure(let failure): try ctx.fail("rv mcp connect: \(failure.message)\n")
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
        case .failure(let failure): try ctx.fail("rv mcp import: \(failure.message)\n")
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
        case .failure(let failure): try ctx.fail("rv mcp onboard: \(failure.message)\n")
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
        case .failure(let failure): try ctx.fail("rv mcp setup: \(failure.message)\n")
        case .success(let text): ctx.writeStdout(text)
        }
    }
}
