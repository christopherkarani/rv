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
        let launch: MCPRemoteLaunch
        switch MCPLaunchPlanner.plan(
            servers: [name], configuration: configuration, secrets: secrets, resolver: resolver, baseEnvironment: [:])
        {
        case .failure(let error): return .failure(CommandFailure(error.message))
        case .success(let planned):
            guard let found = planned.first?.1.remote else { return .failure(CommandFailure("\(name) is not a remote server")) }
            launch = found
        }
        let tokens: MCPOAuthTokens
        switch flow.connect(server: name, launch: launch, clientID: clientID, scope: scope) {
        case .failure(let error): return .failure(CommandFailure("\(name): \(error.message)"))
        case .success(let issued): tokens = issued
        }
        let saved = Mutex(false)
        _ = environment.oauthTokens.withExclusiveLock(name) {
            saved.withLock { $0 = environment.oauthTokens.save(name, tokens) }
        }
        guard saved.withLock({ $0 }) else {
            return .failure(CommandFailure("could not store the OAuth tokens for \(name) (\(oauthStoreLabel(name, environment)))"))
        }
        audit("OAuth connected", ["resource": tokens.resource, "scope": tokens.scope ?? "", "client": tokens.clientID])
        var lines = ["connected \(name); tokens stored in \(oauthStoreLabel(name, environment))"]
        if let granted = tokens.scope { lines.append("scope: \(granted)") }
        lines.append("`rv mcp serve` sends the token and refreshes it; `rv mcp connect \(name) --forget` deletes it")
        return .success(lines.joined(separator: "\n") + "\n")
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
            MCPGatewayRuntime.writeStderrLine("rv mcp: could not append the audit log\n")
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

    static func reviewField(_ text: String) -> String {
        MCPDisplayedText.field(text)
    }

    static func denyMissingIDMessage(_ id: String) -> String {
        "no MCP approval has id \(reviewField(id)) (see `rv mcp pending`)"
    }

    /// Quoted review values. `read_file` plus `shell` does not look like the
    /// single name `read_file, shell`.
    static func quotedReviewFields(_ values: [String]) -> String {
        values.map { value in
            let quoted = reviewField(value)
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(quoted)\""
        }.joined(separator: ", ")
    }

    /// Double-quoted values safe to paste into a shell command: inside
    /// double quotes `$` and backticks still expand, so escape them (and
    /// the quote/backslash `quotedReviewFields` already handles).
    static func shellQuotedReviewFields(_ values: [String]) -> String {
        values.map { value in
            let quoted = reviewField(value)
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "$", with: "\\$")
                .replacingOccurrences(of: "`", with: "\\`")
            return "\"\(quoted)\""
        }.joined(separator: ", ")
    }

    /// Quoted argument names. `path` plus `contents` does not look like the
    /// single name `path, contents`.
    static func displayedArgumentKeys(_ keys: [String]) -> String {
        quotedReviewFields(keys)
    }

    static func deniedLine(server: String, tool: String) -> String {
        "refused \(reviewField(server)) \(reviewField(tool))\n"
    }

    /// Sandbox network and writable paths, or `no sandbox` when the
    /// server declares none (serve refuses it where the cage is
    /// enforced; on a host without one it runs uncaged).
    static func sandboxLines(_ server: MCPServerDefinition, indent: String = "") -> [String] {
        guard let sandbox = server.sandbox else { return ["\(indent)no sandbox"] }
        let writable = quotedReviewFields(
            MCPSandbox.disclosedWritePaths(server: server.name, policy: sandbox))
        return ["\(indent)sandbox network \(sandbox.network)", "\(indent)sandbox writable \(writable)"]
    }

    /// Every env binding, secret binding, and tool-list name, with no clip.
    static func bindingLines(_ server: MCPServerDefinition, indent: String = "") -> [String] {
        var lines: [String] = []
        for (name, value) in server.environment.sorted(by: { $0.key < $1.key }) {
            lines.append("\(indent)env \(reviewField(name))=\(reviewField(value))")
        }
        for (name, secret) in server.secrets.sorted(by: { $0.key < $1.key }) {
            lines.append("\(indent)secret \(reviewField(name))=\(reviewField(secret))")
        }
        if server.tools.allow.isEmpty == false {
            lines.append("\(indent)allow " + quotedReviewFields(server.tools.allow))
        }
        if server.tools.ask.isEmpty == false {
            lines.append("\(indent)ask " + quotedReviewFields(server.tools.ask))
        }
        if server.tools.deny.isEmpty == false {
            lines.append("\(indent)deny " + quotedReviewFields(server.tools.deny))
        }
        for ruled in server.tools.rules {
            lines.append("\(indent)\(ruled.decision.rawValue) \(reviewField(ruled.rule.summary))")
        }
        if let remote = server.remote {
            lines.append(
                "\(indent)remote \(reviewField(MCPRedaction.url(remote.url.absoluteString).display)) (\(remote.transport.rawValue))")
            for (name, value) in remote.headers.sorted(by: { $0.key < $1.key }) {
                lines.append("\(indent)header \(reviewField(name)): \(reviewField(value))")
            }
        }
        return lines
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
        placeholders: MCPPlaceholderLeasing = .unavailable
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
        switch MCPLaunchPlanner.plan(
            servers: names, configuration: verified, secrets: secrets, resolver: resolver,
            baseEnvironment: environment.processEnvironment, oauthTokens: environment.oauthTokens.load, sandbox: sandbox,
            placeholders: placeholders)
        {
        case .failure(let error):
            if case .secretUnavailable(let server, let secret, _) = error {
                // Only the names: the reason may carry resolver detail.
                auditOrLog(
                    AuditEvent(
                        time: Date(), kind: .mcpApproval, decision: .denied, subject: server,
                        reason: MCPAuditVocabulary.secretRefusedAtLaunch, source: "rv mcp serve",
                        detail: ["server": server, "secret": secret]),
                    configDirectory: environment.configDirectory)
            }
            return .failure(refusal(MCPServeRefusal.cause(of: error), error.message))
        case .success(let planned): return .success(MCPServePlan(configuration: verified, launches: planned))
        }
    }

    /// How serve starts a server again after it went away: planned alone,
    /// as at serve start, from the configuration `plan` was made from (the
    /// one serve verified and started with; mcp.json is not read again).
    /// Its secrets are resolved again, a placeholder server gets a new
    /// lease, and a caged one a new cage and proxy (the old proxy is
    /// stopped), as a first launch gets them.
    static func relaunch(
        plan: MCPServePlan, environment: MCPEnvironment, secrets: SecretsConfiguration,
        resolver: SecretResolver, placeholders: MCPPlaceholderLeasing,
        sandbox: @escaping @Sendable () -> (MCPServerDefinition, MCPUpstreamLaunch, MCPCageReach) -> Result<MCPUpstreamLaunch, MCPLaunchError>
    ) -> MCPGatewayRuntime.Relaunch {
        let configuration = plan.configuration
        return { server in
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

    /// Every server that will be signed: command, arguments, tool policy, env
    /// bindings, secret bindings, and every allow, ask, and deny name.
    /// The digest is of that whole text. Nothing is clipped. `routes` are
    /// the host config rewrites `rv mcp add` makes after the import, so one
    /// confirmation covers both.
    static func importPresenceReview(
        servers: [MCPServerDefinition], routes: [String] = []
    ) -> (shown: String, reason: String) {
        let policy = "ask before every tool"
        let lines = servers.flatMap { server -> [String] in
            let command = reviewField(server.name) + ": " + quotedReviewFields([server.command] + server.args)
            return ["\(command) (\(policy))"] + bindingLines(server) + sandboxLines(server)
                + reviewedServerLines(server)
        }
        let body = (["tools: \(policy)"] + lines + routes).joined(separator: "\n")
        let digest = RVDigest.sha256Hex(Array(body.utf8))
        return (body + "\nsha256 \(digest)\n", "rv: import sha256 \(digest)\n\(body)")
    }

    static func importServers(
        host: MCPHost, names: [String], project: URL?, dryRun: Bool, environment: MCPEnvironment,
        toolModeForFreshConfig: MCPToolMode? = nil,
        show: @escaping @Sendable (String) -> Void = { _ in }
    ) async -> Result<String, CommandFailure> {
        let base: MCPStoredConfiguration
        switch readSnapshot(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): base = loaded
        }
        let configuration = base.configuration
        let secrets: SecretsConfiguration
        switch SecretsConfiguration.load(configDirectory: environment.configDirectory) {
        case .failure(let error): return .failure(CommandFailure(error.message))
        case .success(let loaded): secrets = loaded
        }
        let inventory = MCPInventory.discover(home: environment.home, project: project, environment: environment.processEnvironment)
        var seen = Set<String>()
        let entries = inventory.entries.filter { entry in
            entry.host == host && (names.isEmpty || names.contains(entry.name)) && seen.insert(entry.name).inserted
        }
        let missing = names.filter { name in entries.contains { $0.name == name } == false }
        guard missing.isEmpty else {
            let shown = missing.map(reviewField).joined(separator: ", ")
            return .failure(CommandFailure("\(host.rawValue) has no MCP server named \(shown)"))
        }
        let plan = MCPImport.plan(entries: entries, configuration: configuration, secrets: secrets)
        var lines: [String] = []
        for server in plan.servers {
            var detail = "import \(reviewField(server.name)): \(reviewField(server.command))"
            var names = Set(server.secrets.values).union(server.args.flatMap { MCPSecretReference.names(in: $0) ?? [] })
            if let remote = server.remote {
                detail = "import \(reviewField(server.name)): "
                    + "\(reviewField(MCPRedaction.url(remote.url.absoluteString).display)) (\(remote.transport.rawValue))"
                names.formUnion(remote.secretNames)
            }
            if names.isEmpty == false {
                detail += " (credentials → rv secrets " + names.sorted().map(reviewField).joined(separator: ", ") + ")"
            }
            if server.remote == nil, let sandbox = server.sandbox {
                detail += " · " + MCPImport.sealedNote(sandbox)
            }
            lines.append(detail)
        }
        lines += plan.skipped.map { "skip \(reviewField($0.name)): \(reviewField($0.reason))" }
        lines += plan.notes.map { "note \(reviewField($0))" }
        guard plan.servers.isEmpty == false else {
            return .success((lines + ["nothing to import"]).joined(separator: "\n") + "\n")
        }
        if dryRun { return .success((lines + ["dry run: nothing written"]).joined(separator: "\n") + "\n") }
        if case .failure(let failure) = await commitImport(
            plan, base: base, secrets: secrets, environment: environment,
            toolModeForFreshConfig: toolModeForFreshConfig, show: show)
        {
            return .failure(failure)
        }
        lines.append("wrote mcp.json\(plan.secrets.isEmpty ? "" : " and secrets.json (values in \(SecretKeychain.storeName), service \(SecretKeychain.service))")")
        if toolModeForFreshConfig != nil, configuration.servers.isEmpty {
            lines.append("tool mode search: clients see only rv_search_tools and rv_call_tool")
        }
        if plan.servers.contains(where: { $0.remote == nil }) {
            lines.append("local servers are sealed: each reaches only the sites in its sandbox.hosts; add any it needs to mcp.json, then `rv mcp trust`")
        }
        lines.append("every tool asks for approval until you allow it (mcp.json \"tools\" or `rv mcp approve <id> --always`)")
        lines.append("next: `rv mcp setup --host \(host.rawValue)` routes the host through rv")
        return .success(lines.joined(separator: "\n") + "\n")
    }

    /// One-command onboarding: import the host's servers, then route the host
    /// through `rv mcp serve`. The import asks for presence once; setup asks
    /// nothing, so the whole flow needs a single confirmation.
    static func onboard(
        host: MCPHost, names: [String], project: URL?, dryRun: Bool,
        rvPath: String, environment: MCPEnvironment,
        show: @escaping @Sendable (String) -> Void = { _ in }
    ) async -> Result<String, CommandFailure> {
        if dryRun == false, environment.hasTerminal() == false {
            return .failure(needsTerminal("onboard --host \(host.rawValue)", "nothing was imported"))
        }
        let imported: String
        switch await importServers(
            host: host, names: names, project: project, dryRun: dryRun,
            environment: environment, toolModeForFreshConfig: .search, show: show)
        {
        case .failure(let failure): return .failure(failure)
        case .success(let text): imported = text
        }
        if dryRun {
            return .success(imported + "dry run: setup not run\n")
        }
        switch setup(
            host: host, names: names, project: project, undo: false, rvPath: rvPath,
            environment: environment)
        {
        case .failure(let failure):
            return .failure(CommandFailure(imported + "setup failed: \(failure.message)"))
        case .success(let routed):
            return .success(imported + routed)
        }
    }

    /// What the device owner sees before secrets are stored or mcp.json is signed.
    /// Every literal env value, header, argument, description, writable path,
    /// tool glob, and secret binding is listed. Controls are escaped so a
    /// terminal cannot erase the password. Classified secrets stay in the
    /// Keychain and appear here only as names.
    /// Nothing in the plan is signed unless the review the device owner sees
    /// contains each value in the same spelling the terminal will show.
    static func reviewShowsEveryLiteral(_ plan: MCPImportPlan, _ review: String) -> Bool {
        guard reviewConceals(review) == false else { return false }
        let lines = Set(review.split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
        for server in plan.servers where reviewLists(server, lines: lines, review: review) == false {
            return false
        }
        return true
    }

    /// Nothing is signed unless the trust review lists every value that the
    /// original bytes contain, in the spelling the terminal will show.
    static func trustReviewShowsEveryLiteral(_ configuration: MCPConfiguration, _ review: String) -> Bool {
        guard reviewConceals(review) == false else { return false }
        let lines = Set(review.split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
        for server in configuration.servers where reviewLists(server, lines: lines, review: review) == false {
            return false
        }
        return true
    }

    private static func reviewedServerLines(_ server: MCPServerDefinition) -> [String] {
        var lines: [String] = []
        if let remote = server.remote {
            let transport = remote.transport == .sse ? "legacy SSE" : "streamable HTTP"
            let shown = MCPRedaction.url(remote.url.absoluteString)
            let address = shown.leaked ? shown.display : remote.url.absoluteString
            lines.append("  \(server.name): \(visible(address)) (remote, \(transport))")
            for name in remote.headers.keys.sorted() {
                let value = remote.headers[name] ?? ""
                lines.append("    \(name): \(visible(value))")
                let secrets = MCPSecretReference.names(in: value) ?? []
                if secrets.isEmpty == false {
                    lines.append("    \(name) → secret \(secrets.map(visible).joined(separator: ", "))")
                }
            }
        } else {
            lines.append("  \(server.name): \(visible(server.command))")
            lines.append("    command: \(visible(server.command))")
        }
        if let description = server.description {
            lines.append("    description: \(visible(description))")
        }
        for name in server.environment.keys.sorted() {
            lines.append("    \(name)=\(visible(server.environment[name] ?? ""))")
        }
        for variable in server.secrets.keys.sorted() {
            if let name = server.secrets[variable] {
                lines.append("    \(variable) → secret \(visible(name))")
            }
        }
        for arg in server.args {
            lines.append("    argument: \(visible(arg))")
            for name in MCPSecretReference.names(in: arg) ?? [] {
                lines.append("    argument → secret \(visible(name))")
            }
        }
        for glob in server.tools.allow { lines.append("    allow \(visible(glob))") }
        for glob in server.tools.ask { lines.append("    ask \(visible(glob))") }
        for glob in server.tools.deny { lines.append("    deny \(visible(glob))") }
        for path in server.sandbox?.writable ?? [] {
            lines.append("    writable: \(visible(path))")
        }
        for host in server.sandbox?.hosts ?? [] {
            lines.append("    host \(visible(host))")
        }
        if let sandbox = server.sandbox { lines += allowedIPLines(sandbox) }
        for name in server.placeholders {
            lines.append("    placeholder \(visible(name))")
        }
        return lines
    }

    /// One line per owner-set private network, so a trust review shows
    /// every range the file opens beyond public unicast.
    static func allowedIPLines(_ sandbox: MCPSandboxPolicy) -> [String] {
        sandbox.allowedIPs.keys.sorted().flatMap { host in
            (sandbox.allowedIPs[host]?.entries ?? []).map { "    allowed_ips \(visible(host)) \($0)" }
        }
    }

    private static func reviewLists(
        _ server: MCPServerDefinition, lines: Set<String>, review: String
    ) -> Bool {
        if let remote = server.remote {
            let shown = MCPRedaction.url(remote.url.absoluteString)
            if shown.leaked { return false }
            if review.contains(visible(remote.url.absoluteString)) == false { return false }
            for (name, value) in remote.headers where lines.contains("    \(name): \(visible(value))") == false {
                return false
            }
        } else if lines.contains("    command: \(visible(server.command))") == false {
            return false
        }
        if let description = server.description, lines.contains("    description: \(visible(description))") == false {
            return false
        }
        for (name, value) in server.environment where lines.contains("    \(name)=\(visible(value))") == false {
            return false
        }
        for (variable, name) in server.secrets where lines.contains("    \(variable) → secret \(visible(name))") == false {
            return false
        }
        for arg in server.args where lines.contains("    argument: \(visible(arg))") == false {
            return false
        }
        for glob in server.tools.allow where lines.contains("    allow \(visible(glob))") == false { return false }
        for glob in server.tools.ask where lines.contains("    ask \(visible(glob))") == false { return false }
        for glob in server.tools.deny where lines.contains("    deny \(visible(glob))") == false { return false }
        for path in server.sandbox?.writable ?? [] where lines.contains("    writable: \(visible(path))") == false {
            return false
        }
        for host in server.sandbox?.hosts ?? [] where lines.contains("    host \(visible(host))") == false {
            return false
        }
        if server.sandbox?.enforcement == .audit, lines.contains("    sandbox enforcement audit") == false {
            return false
        }
        if let sandbox = server.sandbox {
            for line in allowedIPLines(sandbox) where lines.contains(line) == false { return false }
        }
        for name in server.placeholders where lines.contains("    placeholder \(visible(name))") == false {
            return false
        }
        return true
    }

    static func setup(
        host: MCPHost, names: [String], project: URL?, undo: Bool, rvPath: String, environment: MCPEnvironment
    ) -> Result<String, CommandFailure> {
        let filter = names.isEmpty ? nil : Set(names)
        let outcome: Result<MCPSetupResult, MCPSetupError>
        if undo {
            outcome = MCPHostSetup.undo(host: host, servers: filter, configDirectory: environment.configDirectory)
        } else {
            let configuration: MCPConfiguration
            switch self.configuration(environment) {
            case .failure(let failure): return .failure(failure)
            case .success(let loaded): configuration = loaded
            }
            let files = MCPHostFile.all(home: environment.home, project: project, environment: environment.processEnvironment)
                .filter { $0.host == host }
            outcome = MCPHostSetup.setup(
                files: files, configuration: configuration, servers: filter, rvPath: rvPath,
                configDirectory: environment.configDirectory)
        }
        switch outcome {
        case .failure(.partial(let applied, let cause)):
            var lines = applied.changed.map { (undo ? "restored " : "routed through rv: ") + $0 }
            lines += applied.backups.map { "previous version kept at " + MCPDisplayedText.field($0) }
            lines.append(cause.message)
            return .failure(CommandFailure(lines.joined(separator: "\n")))
        case .failure(let error):
            return .failure(CommandFailure(error.message))
        case .success(let result):
            var lines = result.changed.map { (undo ? "restored " : "routed through rv: ") + $0 }
            lines += result.skipped.map { "skipped " + $0 }
            lines += result.backups.map { "previous version kept at " + MCPDisplayedText.field($0) }
            if result.manualSteps.isEmpty == false {
                lines.append("\(host.rawValue) keeps MCP servers in TOML; run:")
                lines += result.manualSteps.map { "  " + $0 }
            }
            if lines.isEmpty { lines.append(undo ? "nothing to undo for \(host.rawValue)" : "nothing to change for \(host.rawValue)") }
            if undo == false, result.changed.isEmpty == false {
                lines.append("restart \(host.rawValue) to pick this up; `rv mcp setup --host \(host.rawValue) --undo` reverts it")
            }
            return .success(lines.joined(separator: "\n") + "\n")
        }
    }

    /// The path hosts should launch: argv[0] made absolute (symlinks kept, so upgrades keep working).
    static func rvExecutablePath(arguments: [String] = CommandLine.arguments, environment: [String: String]) -> String {
        let invoked = arguments.first ?? "rv"
        if invoked.contains("/") {
            return URL(fileURLWithPath: invoked).standardizedFileURL.path
        }
        for directory in (environment["PATH"] ?? "").split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent(invoked).path
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return invoked
    }

    static func projectURL(_ raw: String?) -> URL {
        URL(fileURLWithPath: raw ?? FileManager.default.currentDirectoryPath, isDirectory: true).standardizedFileURL
    }
}
