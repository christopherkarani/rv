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

/// What serve launches: the mcp.json `MCPRun.upstreamLaunches` verified,
/// and what it planned from it. Only that function makes one, so serve's
/// relaunches (`MCPRun.relaunch(plan:)`) cannot be planned from any other
/// read of mcp.json.
struct MCPServePlan {
    let configuration: MCPConfiguration
    let launches: [(MCPGatewayCore.Upstream, MCPUpstreamConnection)]

    fileprivate init(configuration: MCPConfiguration, launches: [(MCPGatewayCore.Upstream, MCPUpstreamConnection)]) {
        self.configuration = configuration
        self.launches = launches
    }
}

/// `rv mcp serve` and `connect`: the gateway core, upstream launch plans, and OAuth.
extension MCPRun {
    static func connect(
        server name: String, clientID: String?, scope: String?, forget: Bool, resolver: SecretResolver, flow: MCPOAuthFlow,
        environment: MCPEnvironment
    ) -> Result<String, CommandFailure> {
        let configuration: MCPConfiguration
        switch self.configuration(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): configuration = loaded
        }
        guard let definition = configuration.server(named: name) else {
            return .failure(CommandFailure("mcp.json has no server named \(name)"))
        }
        guard let remote = definition.remote else {
            return .failure(CommandFailure("\(name) runs a local command; only remote (url) servers sign in with OAuth"))
        }
        func audit(_ reason: String, _ detail: [String: String]) {
            MCPRun.auditOrLog(
                AuditEvent(
                    time: Date(), kind: .mcpApproval, decision: .allowed, subject: name, reason: reason, source: "rv mcp connect",
                    detail: detail),
                configDirectory: environment.configDirectory)
        }
        if forget {
            // Under the same interprocess lock as refresh, or a concurrent
            // serve can re-save the tokens being deleted.
            let removed = Mutex<Bool?>(nil)
            _ = environment.oauthTokens.withExclusiveLock(name) {
                removed.withLock { $0 = environment.oauthTokens.remove(name) }
            }
            guard removed.withLock({ $0 }) == true else {
                return .failure(CommandFailure("could not delete the stored OAuth tokens for \(name)"))
            }
            audit("OAuth tokens deleted", [:])
            return .success("deleted the OAuth tokens rv stored for \(name)\n")
        }
        if let problem = environment.integrity.problem { return .failure(CommandFailure(problem)) }
        guard configuration.isBlocked(name) == false else {
            return .failure(CommandFailure("\(name) is blocked by mcp.json or organization policy"))
        }
        guard remote.headers.keys.contains(where: { $0.lowercased() == "authorization" }) == false else {
            return .failure(CommandFailure("\(name) already sends an Authorization header from mcp.json; remove it to sign in with OAuth"))
        }
        let secrets: SecretsConfiguration
        switch SecretsConfiguration.load(configDirectory: environment.configDirectory) {
        case .failure(let error): return .failure(CommandFailure(error.message))
        case .success(let loaded): secrets = loaded
        }
        let tokens: MCPOAuthTokens
        switch signIn(
            to: name, clientID: clientID, scope: scope, configuration: configuration, secrets: secrets, resolver: resolver, flow: flow)
        {
        case .failure(let failure): return .failure(failure)
        case .success(let issued): tokens = issued
        }
        if let failure = keep(tokens, for: name, environment: environment) { return .failure(failure) }
        audit("OAuth connected", ["resource": tokens.resource, "scope": tokens.scope ?? "", "client": tokens.clientID])
        var lines = ["connected \(name); tokens stored in \(oauthStoreLabel(name, environment))"]
        if let granted = tokens.scope { lines.append("scope: \(granted)") }
        lines.append("`rv mcp serve` sends the token and refreshes it; `rv mcp connect \(name) --forget` deletes it")
        return .success(lines.joined(separator: "\n") + "\n")
    }

    /// The browser sign-in on its own: nothing is stored, so `rv mcp add`
    /// can sign in before the one confirmation that adds the server.
    static func signIn(
        to name: String, clientID: String? = nil, scope: String? = nil, configuration: MCPConfiguration,
        secrets: SecretsConfiguration, resolver: SecretResolver, flow: MCPOAuthFlow
    ) -> Result<MCPOAuthTokens, CommandFailure> {
        let launch: MCPRemoteLaunch
        switch MCPLaunchPlanner.plan(
            servers: [name], configuration: configuration, secrets: secrets, resolver: resolver, baseEnvironment: [:])
        {
        case .failure(let error): return .failure(CommandFailure(error.message))
        case .success(let planned):
            guard let found = planned.first?.1.remote else { return .failure(CommandFailure("\(name) is not a remote server")) }
            launch = found
        }
        return flow.connect(server: name, launch: launch, clientID: clientID, scope: scope)
            .mapError { error in
                var failure = CommandFailure("\(name): \(error.message)")
                failure.signIn = MCPSignInText.stop(name, error)
                return failure
            }
    }

    /// Stores a sign-in, under the lock a running serve refreshes with.
    static func keep(_ tokens: MCPOAuthTokens, for name: String, environment: MCPEnvironment) -> CommandFailure? {
        let saved = Mutex(false)
        _ = environment.oauthTokens.withExclusiveLock(name) {
            saved.withLock { $0 = environment.oauthTokens.save(name, tokens) }
        }
        return saved.withLock { $0 }
            ? nil : CommandFailure("could not store the OAuth tokens for \(name) (\(oauthStoreLabel(name, environment)))")
    }

    static func oauthStoreLabel(_ server: String, _ environment: MCPEnvironment) -> String {
        #if os(macOS)
        "the Keychain (service \(MCPOAuthTokenStore.keychainService), account \(server))"
        #else
        environment.configDirectory.appendingPathComponent("\(MCPOAuthTokenStore.directoryName)/\(server).json").path + " (0600)"
        #endif
    }

    /// Appends, or says so on stderr: silently losing audit on a full disk
    /// would let calls proceed unrecorded. Through the gateway's stderr
    /// writer, which fails on a closed stderr where `FileHandle` raised.
    static func auditOrLog(_ event: AuditEvent, configDirectory: URL) {
        if AuditLog.append(event, configDirectory: configDirectory) == false {
            MCPGatewayRuntime.writeStderrLine("[rv mcp] could not append the audit log\n")
        }
    }

    static func auditRecord(_ record: MCPCallRecord, configDirectory: URL) {
        auditOrLog(record.auditEvent(), configDirectory: configDirectory)
    }

    /// The `mcp.call` record written before a call goes upstream. False
    /// when the audit log cannot hold it: the gateway then refuses the call.
    static func recordForward(_ record: MCPCallRecord, configDirectory: URL) -> Bool {
        AuditLog.append(record.auditEvent(), configDirectory: configDirectory)
    }

    /// The gateway `rv mcp serve` runs: approvals from the approval store,
    /// and each call's forward record written to this environment's audit
    /// log before the call goes upstream.
    static func serveCore(
        configuration: MCPConfiguration, upstreams: [MCPGatewayCore.Upstream], environment: MCPEnvironment,
        pinning: MCPToolPinning
    ) -> MCPGatewayCore {
        let configDirectory = environment.configDirectory
        return MCPGatewayCore(
            configuration: configuration,
            upstreams: upstreams,
            approvals: .store(environment.approvals),
            pinning: pinning,
            recordForward: { recordForward($0, configDirectory: configDirectory) })
    }

    /// Plans upstream processes. An untrusted mcp.json is refused before any
    /// command, argument, sandbox, or secret is resolved into a launch.
    /// The plan uses the bytes this call verified, and carries that
    /// configuration for relaunches (`relaunch(plan:)`). A configuration
    /// captured earlier is not launched when it differs.
    static func upstreamLaunches(
        names: [String], configuration: MCPConfiguration, environment: MCPEnvironment, secrets: SecretsConfiguration,
        resolver: SecretResolver,
        sandbox: @escaping (MCPServerDefinition, MCPUpstreamLaunch, MCPCageReach) -> Result<MCPUpstreamLaunch, MCPLaunchError> = { _, launch, _ in
            .success(launch)
        },
        placeholders: MCPPlaceholderLeasing = .unavailable
    ) -> Result<MCPServePlan, CommandFailure> {
        upstreamPlan(
            names: names, configuration: configuration, environment: environment, secrets: secrets, resolver: resolver,
            sandbox: sandbox, placeholders: placeholders
        ).mapError { CommandFailure($0.log) }
    }

    /// `upstreamLaunches`, failing with the refusal serve answers the
    /// client with: the owner's message in `log`, its cause for the agent.
    static func upstreamPlan(
        names: [String], configuration: MCPConfiguration, environment: MCPEnvironment, secrets: SecretsConfiguration,
        resolver: SecretResolver,
        sandbox: @escaping (MCPServerDefinition, MCPUpstreamLaunch, MCPCageReach) -> Result<MCPUpstreamLaunch, MCPLaunchError> = { _, launch, _ in
            .success(launch)
        },
        placeholders: MCPPlaceholderLeasing = .unavailable,
        leavingOut: ((String, MCPServeRefusal) -> Void)? = nil
    ) -> Result<MCPServePlan, MCPServeRefusal> {
        func refusal(_ cause: MCPServeRefusal.Cause, _ log: String) -> MCPServeRefusal {
            MCPServeRefusal(servers: names, cause: cause, log: log)
        }
        let verified: MCPConfiguration
        switch boundConfiguration(environment) {
        case .failure(let failure): return .failure(refusal(.configurationUnusable, failure.message))
        case .success(let bound):
            if let problem = bound.integrity.problem {
                auditOrLog(
                    AuditEvent(
                        time: Date(), kind: .mcpApproval, decision: .info, subject: MCPConfiguration.fileName,
                        reason: problem, source: "rv mcp serve", detail: ["integrity": "untrusted"]),
                    configDirectory: environment.configDirectory)
                let cause: MCPServeRefusal.Cause = bound.integrity == .unsupportedPlatform ? .trustUnavailable : .untrusted
                return .failure(refusal(cause, "\(problem); not launching MCP servers"))
            }
            guard sameStoredConfiguration(configuration, bound.configuration) else {
                let problem = "mcp.json changed while it was being checked"
                auditOrLog(
                    AuditEvent(
                        time: Date(), kind: .mcpApproval, decision: .info, subject: MCPConfiguration.fileName,
                        reason: problem, source: "rv mcp serve", detail: ["integrity": "changed"]),
                    configDirectory: environment.configDirectory)
                return .failure(refusal(.changedWhileChecked, "\(problem); not launching MCP servers"))
            }
            verified = bound.configuration
        }
        func planned(_ servers: [String]) -> Result<[(MCPGatewayCore.Upstream, MCPUpstreamConnection)], MCPServeRefusal> {
            MCPLaunchPlanner.plan(
                servers: servers, configuration: verified, secrets: secrets, resolver: resolver,
                baseEnvironment: environment.processEnvironment, oauthTokens: environment.oauthTokens.load, sandbox: sandbox,
                placeholders: placeholders
            ).mapError(refused)
        }
        func refused(_ error: MCPLaunchError) -> MCPServeRefusal {
            if case .secretUnavailable(let server, let secret, _) = error {
                // Only the names: the reason may carry resolver detail.
                auditOrLog(
                    AuditEvent(
                        time: Date(), kind: .mcpApproval, decision: .denied, subject: server,
                        reason: MCPAuditVocabulary.secretRefusedAtLaunch, source: "rv mcp serve",
                        detail: ["server": server, "secret": secret]),
                    configDirectory: environment.configDirectory)
            }
            return refusal(MCPServeRefusal.cause(of: error), error.message)
        }
        guard let leavingOut else {
            return planned(names).map { MCPServePlan(configuration: verified, launches: $0) }
        }
        // rv's one entry serves every server: one that cannot start (a key
        // it needs is missing) is left out, and the others still run.
        var launches: [(MCPGatewayCore.Upstream, MCPUpstreamConnection)] = []
        var first: MCPServeRefusal?
        for name in names {
            switch planned([name]) {
            case .success(let one): launches += one
            case .failure(let refusal):
                first = first ?? refusal
                leavingOut(name, refusal)
            }
        }
        if launches.isEmpty, let first { return .failure(first) }
        return .success(MCPServePlan(configuration: verified, launches: launches))
    }

    /// How serve starts a server again after it went away: planned alone,
    /// as at serve start, from the configuration `plan` was made from (the
    /// one serve verified and started with; mcp.json is not read again), or
    /// from `latest`, a newer one it verified the same way since.
    /// Its secrets are resolved again, a placeholder server gets a new
    /// lease, and a caged one a new cage and proxy (the old proxy is
    /// stopped), as a first launch gets them.
    static func relaunch(
        plan: MCPServePlan, environment: MCPEnvironment, secrets: SecretsConfiguration,
        resolver: SecretResolver, placeholders: MCPPlaceholderLeasing,
        latest: (@Sendable () -> MCPServeNews.Current)? = nil,
        sandbox: @escaping @Sendable () -> (MCPServerDefinition, MCPUpstreamLaunch, MCPCageReach) -> Result<MCPUpstreamLaunch, MCPLaunchError>
    ) -> MCPGatewayRuntime.Relaunch {
        let served = MCPServeNews.Current(configuration: plan.configuration, secrets: secrets)
        return { server in
            let (configuration, secrets) = { ($0.configuration, $0.secrets) }(latest?() ?? served)
            switch MCPLaunchPlanner.plan(
                servers: [server], configuration: configuration, secrets: secrets, resolver: resolver,
                baseEnvironment: environment.processEnvironment, oauthTokens: environment.oauthTokens.load,
                sandbox: sandbox(), placeholders: placeholders)
            {
            case .failure(let error):
                if case .secretUnavailable(let server, let secret, _) = error {
                    // Only the names, as at serve start.
                    auditOrLog(
                        AuditEvent(
                            time: Date(), kind: .mcpApproval, decision: .denied, subject: server,
                            reason: MCPAuditVocabulary.secretRefusedAtRelaunch, source: "rv mcp serve",
                            detail: ["server": server, "secret": secret]),
                        configDirectory: environment.configDirectory)
                }
                return .failure(error)
            case .success(let planned):
                guard let first = planned.first else { return .failure(.unknownServer(server)) }
                return .success(first)
            }
        }
    }
}
