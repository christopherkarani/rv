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
import Synchronization

struct MCPServe: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "serve",
        abstract: "Run approved MCP servers behind rv's policy gateway (stdio; hosts launch this).")

    @Option(name: .customLong("server"), help: "Server from mcp.json to serve (repeatable). Default: all.")
    var servers: [String] = []

    func run() throws {
        let ctx = CommandContext.current(command: "mcp serve", json: false, robot: false, plain: true, noColor: true)
        let home = try ctx.requireHome()
        var environment = MCPEnvironment.live(home: home)
        environment.oauthTokens = environment.oauthTokens.reporting { message in
            MCPGatewayRuntime.writeStderrLine("[rv mcp] \(message)\n")
        }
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
            MCPGatewayRuntime.writeStderrLine("[rv mcp] \(message)\n")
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
                for line in MCPReview.placeholderBindingLog(server: server, definitions: definitions) { log(line) }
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
