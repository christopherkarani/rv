import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVIsolationCore

/// The environment one launch receives for its profile's secrets, plus the
/// placeholders to revoke when the runtime ends.
package struct SecretLease: Sendable {
    package let placeholders: [SecretPlaceholder]
    package let environment: [(name: String, value: String)]
    /// The real values behind the placeholders (an AWS set and each of its
    /// parts; a platform's own stand-in), so an uncontained launch can drop any inherited variable
    /// that holds one. Never printed (`SecretValue` redacts itself).
    package let realValues: [SecretValue]
    /// The definitions staged, as loaded for this lease.
    package let definitions: [SecretDefinition]

    package init(
        placeholders: [SecretPlaceholder], environment: [(name: String, value: String)],
        realValues: [SecretValue] = [], definitions: [SecretDefinition] = []
    ) {
        self.placeholders = placeholders
        self.environment = environment
        self.realValues = realValues
        self.definitions = definitions
    }

    package static let empty = SecretLease(placeholders: [], environment: [])
}

package enum SecretLeaseError: Error, Sendable, Equatable, CustomStringConvertible {
    /// `"\(error)"` prints `message`, never the case name.
    package var description: String { message }

    case configuration(SecretsConfigurationError)
    case unknownSecret(String)
    case resolution(secret: String, SecretResolutionError)
    case gatewayUnavailable
    case environmentValueUnusable(String)
    case organizationPolicy(String)
    case expired(secret: String, at: Date)
    /// The profile's output is not a usable credential set. Never quotes it.
    case awsCredentialsUnusable(String)
    /// Two secrets in one launch would set the same variable, e.g. two AWS profiles.
    case variableCollision(variable: String, secrets: [String])
    /// A path in the definition's `binaries` cannot be pinned: not a regular
    /// file now, or one nothing would ever run as (a script, a developer shim).
    case binaryUnavailable(secret: String, path: String, reason: GatewayBinaryPin.Unpinnable)
    /// A placeholders-only lease named a secret delivered as its real value.
    case realValueDelivery(String)
    /// A placeholders-only lease named a secret its agent filter would skip.
    case agentScoped(secret: String, agents: [String])
    /// A placeholders-only lease named the box git secret, which is only
    /// ever staged pinned to one repository (`BoxAgentLaunchPlan.narrowing`).
    case gitNotNarrowed(String)

    package var message: String {
        switch self {
        case .configuration(let error): error.message
        case .unknownSecret(let name): "secret \(name) is not defined in secrets.json"
        case .resolution(let name, let error): "secret \(name): \(error.message)"
        case .gatewayUnavailable: "secret gateway could not start"
        case .environmentValueUnusable(let name):
            "secret \(name) cannot be delivered as an environment variable (not UTF-8 text or over 8 KiB)"
        case .organizationPolicy(let reason): "organization policy: \(reason)"
        case .expired(let name, let date):
            "secret \(name) expired at \(SecretExpiry.text(date)); store a new value and expiry with "
                + "`\(CommandVocabulary.Alias.secretsAdd.invocation) \(name) --expires DATE`, or update its expires in secrets.json"
        case .awsCredentialsUnusable(let name):
            "secret \(name): \(AWSSigningBinding.unusableCredentials) "
                + "(expected credential_process JSON with AccessKeyId, SecretAccessKey, and a valid Expiration)"
        case .variableCollision(let variable, let secrets):
            "secrets \(secrets.joined(separator: " and ")) would both set \(variable); stage one per launch"
        case .binaryUnavailable(let name, let path, let reason):
            "secret \(name): binary \(path) in its binaries list \(reason.reason)"
        case .realValueDelivery(let name):
            "secret \(name) is delivered as an environment variable, so its real value would be in the "
                + "command's environment; only gateway and awsSigV4 secrets can be staged here"
        case .agentScoped(let name, let agents):
            "secret \(name) stages only for \(agents.joined(separator: ", ")); this launch carries no agent tag"
        case .gitNotNarrowed(let name):
            "secret \(name) is staged only for a box agent, pinned to its project's GitHub repository"
        }
    }
}

/// Per-workspace owner of the secret gateway. Each launch leases fresh
/// placeholders; they die with the runtime.
package final class SecretLaunchBroker: @unchecked Sendable {
    /// How often AWS credentials are re-read when `refresh` is unset: well
    /// inside the shortest STS session (15 minutes), so the gateway does not
    /// sign with an expired one.
    static let awsRefreshInterval: TimeInterval = 300

    private let configDirectory: URL
    private let resolver: SecretResolver
    private let gateway: SecretGateway
    private let workspace: String?
    private let managed: @Sendable () -> ManagedPolicyState
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var fingerprinter: SecretFingerprinter??
    private var byRuntime: [String: [SecretPlaceholder]] = [:]

    package init(
        configDirectory: URL,
        resolver: SecretResolver,
        transport: SecretUpstreamTransport = .urlSession,
        peers: GatewayPeerCheck = .runtime,
        workspace: String?,
        managed: (@Sendable () -> ManagedPolicyState)? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        approvalTiming: GatewayApprovalTiming = .standard
    ) {
        self.configDirectory = configDirectory
        self.resolver = resolver
        self.workspace = workspace
        self.managed = managed ?? { ManagedPolicyLocation.installed.load(serialsIn: configDirectory) }
        self.now = now
        let directory = configDirectory
        gateway = SecretGateway(
            transport: transport,
            peers: peers,
            audit: { record in
                let landed = AuditLog.append(Self.auditEvent(record, workspace: workspace), configDirectory: directory)
                if let finding = Self.misuseEvent(record, workspace: workspace) {
                    _ = AuditLog.append(finding, configDirectory: directory)
                }
                return landed
            },
            now: now,
            approvalTiming: approvalTiming)
    }

    package static func production(workspace: String?) -> SecretLaunchBroker? {
        guard let home = HomeDirectory.processValidatedHome(),
            let directory = HomeDirectory.configRoot(for: home)
        else { return nil }
        return SecretLaunchBroker(
            configDirectory: directory, resolver: .live(home: home), workspace: workspace)
    }

    deinit {
        gateway.stop()
    }

    package var gatewayPort: Int? { gateway.port }

    /// Resolves `names` for one launch. Secrets whose `agents` filter
    /// excludes `agent` are skipped, mirroring keychain entries. Any other
    /// failure stages nothing.
    ///
    /// `placeholdersOnly` is for launches outside a cage: checked against
    /// the definitions loaded here, it refuses an environment-delivered
    /// secret (its real value would land in the environment) and one the
    /// agent filter would skip, instead of staging or dropping it.
    ///
    /// `runtime` names the launch in the staged records and, from the
    /// start, in every gateway record for these placeholders. `command`
    /// (`rv run`'s `SecretRunCommand.label`) names what the launch runs in
    /// the staged records, so `rv keys` can say which command used a key.
    ///
    /// `narrowing` moves a gateway secret's upstream deeper for this lease
    /// only (a box pins its git secret to the project's repository); one
    /// that would widen the stored binding is ignored. The box git secret
    /// (`RV_GIT_GITHUB`, stored for all of github.com) is never staged
    /// without a narrowing to one repository: a launch that has none (not
    /// a box agent, no GitHub remote, an unreadable `.git/config`) leaves
    /// it out, and a placeholders-only lease that names it is refused.
    package func lease(
        names: [String], agent: String?, placeholdersOnly: Bool = false, runtime: String? = nil,
        command: String? = nil, narrowing: [String: URL] = [:], gatewayPort: Int? = nil
    ) -> Result<SecretLease, SecretLeaseError> {
        guard names.isEmpty == false else { return .success(.empty) }
        let configuration: SecretsConfiguration
        switch SecretsConfiguration.load(configDirectory: configDirectory) {
        case .failure(let error): return .failure(.configuration(error))
        case .success(let loaded): configuration = loaded
        }
        var definitions: [SecretDefinition] = []
        for name in names {
            guard let definition = configuration.secret(named: name) else { return .failure(.unknownSecret(name)) }
            if placeholdersOnly {
                if definition.delivery == .environment { return .failure(.realValueDelivery(name)) }
                if definition.stages(forAgent: agent) == false {
                    return .failure(.agentScoped(secret: name, agents: definition.agents ?? []))
                }
            }
            guard definition.stages(forAgent: agent) else { continue }
            if case .gateway(let stored) = definition.delivery,
                Self.gatewayBinding(name: name, stored: stored, narrowing: narrowing) == nil
            {
                if placeholdersOnly { return .failure(.gitNotNarrowed(name)) }
                continue
            }
            definitions.append(definition)
        }
        var stagedBy: [String: String] = [:]
        for definition in definitions {
            for variable in definition.stagedVariables {
                if let other = stagedBy.updateValue(definition.name, forKey: variable) {
                    return .failure(.variableCollision(variable: variable, secrets: [other, definition.name]))
                }
            }
        }
        var placeholders: [SecretPlaceholder] = []
        var environment: [(name: String, value: String)] = []
        var realValues: [SecretValue] = []
        var staged: [AuditEvent] = []
        func fail(_ error: SecretLeaseError) -> Result<SecretLease, SecretLeaseError> {
            gateway.revoke(placeholders)
            return .failure(error)
        }
        // Like an unresolvable secret, an expired or forbidden one fails the launch rather than being dropped.
        let released: [ReleasedSecret]
        switch SecretRelease(resolver: resolver, managed: managed(), now: now).release(definitions, to: .cage) {
        case .failure(let refusal): return .failure(Self.leaseError(refusal))
        case .success(let secrets): released = secrets
        }
        for secret in released {
            let definition = secret.definition
            let name = definition.name
            let value = secret.value
            let expires = secret.expires
            let fingerprint = fingerprint(value, of: definition)
            // rv's own stand-in is the same word everywhere and no secret. A platform's, read
            // from a variable, spends its key from this machine, so a copy counts as the value.
            if definition.source != .platform(variable: nil) { realValues.append(value) }
            if case .awsSigV4 = definition.delivery, let set = AWSCredentialSet(value) {
                realValues.append(contentsOf: set.values)
            }
            var pins: [GatewayBinaryPin] = []
            for path in definition.binaries ?? [] {
                switch GatewayBinaryPin.pin(path) {
                case .success(let pin): pins.append(pin)
                case .failure(let reason): return fail(.binaryUnavailable(secret: name, path: path, reason: reason))
                }
            }
            switch definition.delivery {
            case .environment:
                // Release guarantees text within the environment limit for this delivery.
                guard let text = secret.text else { return fail(.environmentValueUnusable(name)) }
                environment.append((name, text))
            case .gateway(let stored):
                guard let binding = Self.gatewayBinding(name: name, stored: stored, narrowing: narrowing) else {
                    return fail(.gitNotNarrowed(name))
                }
                guard case .success = gateway.start(preferring: gatewayPort), let baseURL = gateway.baseURL(secret: name) else {
                    return fail(.gatewayUnavailable)
                }
                let placeholder = SecretPlaceholder.mint(prefix: binding.placeholderPrefix)
                var entry = SecretGateway.Entry(
                    secret: name, prefix: binding.placeholderPrefix, value: value,
                    upstream: binding.upstream, fingerprint: fingerprint, runtime: runtime,
                    surfaces: binding.surfaces, rules: binding.rules, expires: expires,
                    refresh: refreshPolicy(definition, marker: secret.version), approvals: binding.approvalRules,
                    binaries: pins)
                entry.heldByPlatform = definition.source.isHeldByPlatform
                gateway.register(placeholder, entry: entry)
                placeholders.append(placeholder)
                environment.append((name, placeholder.text))
                environment.append((binding.baseURLEnv, baseURL))
            case .awsSigV4(let binding):
                guard case .success = gateway.start(preferring: gatewayPort), let baseURL = gateway.baseURL(secret: name) else {
                    return fail(.gatewayUnavailable)
                }
                // The SDK signs with these; the gateway discards that signature.
                let placeholder = SecretPlaceholder.mint(prefix: "")
                gateway.register(placeholder, entry: SecretGateway.Entry(
                    secret: name, value: value, upstream: binding.upstream, fingerprint: fingerprint,
                    runtime: runtime, rules: binding.rules, expires: expires,
                    refresh: refreshPolicy(definition, marker: secret.version), signing: binding,
                    approvals: binding.approvalRules, binaries: pins))
                placeholders.append(placeholder)
                environment.append(("AWS_ACCESS_KEY_ID", placeholder.text))
                environment.append(("AWS_SECRET_ACCESS_KEY", Self.throwawaySecret()))
                environment.append(("AWS_REGION", binding.region))
                environment.append((binding.endpointEnv, baseURL))
            }
            staged.append(AuditEvent(
                time: Date(), kind: .secretUse, decision: .info, subject: name,
                reason: definition.source.isHeldByPlatform
                    ? "staged for launch; your platform adds the key" : "staged for launch",
                workspace: workspace, runtime: runtime, agent: agent,
                source: "secret-broker",
                detail: Self.compact([
                    "event": "staged",
                    "command": command,
                    "delivery": definition.delivery.kind,
                    "provider": definition.source.kind.rawValue,
                    "fingerprint": fingerprint,
                ])))
        }
        for event in staged { _ = AuditLog.append(event, configDirectory: configDirectory) }
        return .success(SecretLease(
            placeholders: placeholders, environment: environment, realValues: realValues,
            definitions: released.map(\.definition)))
    }

    /// The binding a lease registers for a gateway secret: narrowed when
    /// the launch narrows it, else as stored. The box git secret has no
    /// stored fallback: nil unless it is pinned to one GitHub repository.
    static func gatewayBinding(
        name: String, stored: SecretGatewayBinding, narrowing: [String: URL]
    ) -> SecretGatewayBinding? {
        let narrowed = narrowing[name].flatMap { stored.narrowed(to: $0) }
        guard name == BoxGitAccess.secretName else { return narrowed ?? stored }
        guard let narrowed, narrowed.upstream.scheme == "https", narrowed.upstream.host == "github.com",
            GitHubRemote(remoteURL: narrowed.upstream.absoluteString)?.httpsURL == narrowed.upstream.absoluteString
        else { return nil }
        return narrowed
    }

    /// Organization rules for a resource profile's `keychain` entries, checked
    /// before any is read so a refused launch prompts for nothing.
    package func profileKeychainRefusal(_ entries: [RuntimeResourceProfile.KeychainEntry]) -> SecretLeaseError? {
        guard entries.isEmpty == false else { return nil }
        return Self.profileKeychainRefusal(entries, managed: managed())
    }

    /// An invalid policy refuses every entry, like it refuses every secret.
    package static func profileKeychainRefusal(
        _ entries: [RuntimeResourceProfile.KeychainEntry], managed: ManagedPolicyState
    ) -> SecretLeaseError? {
        guard let first = entries.first else { return nil }
        if let reason = managed.invalidReason {
            return .organizationPolicy("invalid, so keychain entries are not staged: \(reason)")
        }
        guard let rule = SecretOrganizationRules.profileKeychainRule(policy: managed.policy) else { return nil }
        return .organizationPolicy(rule.message(secret: "resource profile keychain entry $\(first.env)"))
    }

    package func bind(_ lease: SecretLease, runtime: String) {
        guard lease.placeholders.isEmpty == false else { return }
        gateway.bind(lease.placeholders, runtime: runtime)
        lock.lock()
        byRuntime[runtime, default: []].append(contentsOf: lease.placeholders)
        lock.unlock()
    }

    /// Called once the runtime is spawned and before it runs: from then on
    /// only that runtime's processes may spend the lease.
    package func bind(_ lease: SecretLease, processGroup: ProcessGroupFact) {
        guard lease.placeholders.isEmpty == false else { return }
        gateway.bind(lease.placeholders, processGroup: processGroup)
    }

    /// A box seat that joined an open box: its agent reaches the gateway
    /// through the box's holder (`BoxHolderGroup`), so the holder spends too.
    package func bind(_ lease: SecretLease, boxHolder: ProcessGroupFact) {
        guard lease.placeholders.isEmpty == false else { return }
        gateway.bind(lease.placeholders, boxHolder: boxHolder)
    }

    /// The runtime's admission channel files `approve` requests for a human.
    /// Without one, a request an `approve` rule matches is refused.
    package func bind(_ lease: SecretLease, approver: SecretRequestApprover) {
        guard lease.placeholders.isEmpty == false else { return }
        gateway.bind(lease.placeholders, approver: approver)
    }

    /// Box launches read every request through the edge rule tables
    /// (GitHub, publish, AWS); `projectRoot` names the project whose remote scopes GitHub.
    package func guardEdge(_ lease: SecretLease, projectRoot: String) {
        guard lease.placeholders.isEmpty == false else { return }
        gateway.guardEdge(lease.placeholders, scope: GitHubEdgeScope.read(projectRoot: projectRoot))
    }

    package func revoke(_ lease: SecretLease) {
        gateway.revoke(lease.placeholders)
    }

    /// The gateway's base URL for `secret`, starting the gateway if needed.
    package func startedGatewayBaseURL(secret: String) -> String? {
        guard case .success = gateway.start() else { return nil }
        return gateway.baseURL(secret: secret)
    }

    /// Registers a placeholder minted outside a lease (the box copy's masked keys).
    package func registerWithGateway(_ placeholder: SecretPlaceholder, entry: SecretGateway.Entry) {
        gateway.register(placeholder, entry: entry)
    }

    /// Whether the gateway holds an entry for `placeholder` right now.
    package func isRegisteredWithGateway(_ placeholder: SecretPlaceholder) -> Bool {
        gateway.entry(placeholder.token) != nil
    }

    package func revoke(runtime: String) {
        lock.lock()
        let placeholders = byRuntime.removeValue(forKey: runtime) ?? []
        lock.unlock()
        gateway.revoke(placeholders)
    }

    package func stop() {
        lock.lock()
        byRuntime.removeAll()
        lock.unlock()
        gateway.stop()
    }

    var liveCount: Int { gateway.liveCount }

    /// Keychain sources are probed for changes; a `refresh` interval re-reads any source.
    private func refreshPolicy(_ launched: SecretDefinition, marker: String?) -> SecretRefreshPolicy? {
        var probe: (@Sendable () -> String?)?
        if case .keychain = launched.source {
            let resolver = resolver
            probe = { resolver.version(launched.source) }
        }
        var interval = launched.refresh?.timeInterval
        // Session credentials expire, so an AWS profile is always re-read, at
        // least as often as the AWS cadence whatever `refresh` says.
        if case .awsSigV4 = launched.delivery { interval = min(interval ?? Self.awsRefreshInterval, Self.awsRefreshInterval) }
        // An access token is re-minted on the pace of its own lifetime.
        var followsExpiry = false
        if case .oauth = launched.source { followsExpiry = true }
        guard interval != nil || probe != nil || followsExpiry else { return nil }
        let directory = configDirectory
        let name = launched.name
        let withdrawn: @Sendable () -> Bool = {
            guard case .success(let configuration) = SecretsConfiguration.load(configDirectory: directory) else { return false }
            return configuration.secret(named: name) == nil
        }
        return SecretRefreshPolicy(
            interval: interval, marker: marker, probe: probe, followsExpiry: followsExpiry, withdrawn: withdrawn
        ) {
            [weak self] in
            guard let self else { return .failure(.providerUnavailable("the workspace secret broker has stopped")) }
            return self.reresolve(launched)
        }
    }

    /// The definition on file now, if it still names the launch source and
    /// delivery. A different one would hand a running placeholder a value
    /// it was never bound to; that needs a new session.
    private func reresolve(_ launched: SecretDefinition) -> Result<SecretRefreshed, SecretResolutionError> {
        let name = launched.name
        guard case .success(let configuration) = SecretsConfiguration.load(configDirectory: configDirectory) else {
            return .failure(.failed("secrets.json could not be read"))
        }
        guard let current = configuration.secret(named: name) else {
            return .failure(.notFound("\(name) is no longer defined in secrets.json"))
        }
        guard current.source == launched.source, current.delivery.route == launched.delivery.route else {
            return .failure(.failed("\(name) now has a different source or delivery; start a new session to use it"))
        }
        // Past the definition's own expiry nothing is minted: the exchange would rotate the
        // refresh token only for the gateway to refuse the result.
        switch SecretRelease(resolver: resolver, managed: managed(), now: now).release([current], to: .cage) {
        case .success(let released):
            guard let secret = released.first else { return .failure(.failed("\(name) could not be released")) }
            return .success(SecretRefreshed(
                value: secret.value, fingerprint: fingerprint(secret.value, of: launched), expires: secret.expires))
        case .failure(.policyInvalid(let reason)):
            return .failure(.failed("organization policy is invalid: \(reason)"))
        case .failure(.refused(_, let reason)):
            switch reason {
            case .organizationPolicy(let rule): return .failure(.failed("organization policy: \(rule.message(secret: name))"))
            case .expired:
                return .failure(.failed("\(name) has passed its expiry; extend it with `\(CommandVocabulary.Alias.secretsAdd.invocation) \(name) --expires`"))
            case .resolution(let error): return .failure(error)
            case .unusableToken: return .failure(.invalidValue(OAuthAccessToken.unusable))
            case .unusableCredentials: return .failure(.invalidValue(AWSSigningBinding.unusableCredentials))
            case .gatewayOnly, .unusableEnvironmentValue, .notText, .lineBreak:
                return .failure(.invalidValue("not usable for its delivery"))
            }
        }
    }

    /// The launch-time wording for a refused release.
    static func leaseError(_ refusal: SecretRefusal) -> SecretLeaseError {
        switch refusal {
        case .policyInvalid(let reason): return .organizationPolicy("invalid, so secrets are not staged: \(reason)")
        case .refused(let name, let reason):
            switch reason {
            case .organizationPolicy(let rule): return .organizationPolicy(rule.message(secret: name))
            case .expired(let date): return .expired(secret: name, at: date)
            case .resolution(let error): return .resolution(secret: name, error)
            case .unusableToken: return .resolution(secret: name, .invalidValue(OAuthAccessToken.unusable))
            case .unusableCredentials: return .awsCredentialsUnusable(name)
            case .gatewayOnly, .unusableEnvironmentValue, .notText, .lineBreak: return .environmentValueUnusable(name)
            }
        }
    }

    /// A random stand-in for `AWS_SECRET_ACCESS_KEY`: SDKs need one to sign,
    /// and the signature it makes is discarded.
    static func throwawaySecret() -> String {
        var generator = SystemRandomNumberGenerator()
        return "rv-unused-" + (0..<20).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }
            .joined()
    }

    /// Nil for a key the platform holds: a fingerprint of its stand-in would pass for the key's.
    private func fingerprint(_ value: SecretValue, of definition: SecretDefinition) -> String? {
        guard definition.source.isHeldByPlatform == false else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if fingerprinter == nil {
            fingerprinter = .some(SecretFingerprinter.load(configDirectory: configDirectory))
        }
        return (fingerprinter ?? nil)?.fingerprint(value)
    }

    static func auditEvent(_ record: SecretUseRecord, workspace: String?) -> AuditEvent {
        let decision: AuditDecision =
            switch record.activity {
            case .brokered: .allowed
            case .blocked, .refused: .denied
            case .error, .refreshFailed: .failed
            case .refreshed: .info
            }
        if record.activity == .refreshed || record.activity == .refreshFailed {
            return AuditEvent(
                time: Date(), kind: .secretUse, decision: decision, subject: record.secret ?? "unknown",
                reason: record.reason, workspace: workspace, runtime: record.runtime, source: "secret-gateway",
                detail: compact([
                    "event": "refresh",
                    "activity": record.activity.rawValue,
                    "upstream": record.upstreamHost,
                    "fingerprint": record.fingerprint,
                ]))
        }
        return AuditEvent(
            time: Date(),
            kind: .secretUse,
            decision: decision,
            subject: record.secret ?? "unknown",
            reason: record.reason,
            workspace: workspace,
            runtime: record.runtime,
            source: "secret-gateway",
            detail: compact([
                "event": record.stage == .forward ? "forward" : "request",
                "activity": record.activity.rawValue,
                "refusal": record.refusal?.code,
                "method": record.method,
                "path": record.path,
                "surfaces": record.surfaces.isEmpty ? nil : record.surfaces.joined(separator: ","),
                "status": record.stage == .forward ? nil : String(record.status),
                "upstreamStatus": record.upstreamStatus.map(String.init),
                "upstream": record.upstreamHost,
                "fingerprint": record.fingerprint,
                "responseBytes": record.stage == .forward ? nil : String(record.responseBytes),
                "durationMs": record.stage == .forward ? nil : String(record.durationMilliseconds),
            ])
        )
    }

    /// A high-severity finding for a request the secret's own policy refused.
    /// Names the secret, refusal, method, and redacted path; never a value,
    /// placeholder, or query string. Every blocked record raises one, even
    /// without a refusal, so the alert fails closed.
    static func misuseEvent(_ record: SecretUseRecord, workspace: String?) -> AuditEvent? {
        guard record.activity == .blocked else { return nil }
        return AuditEvent(
            time: Date(),
            kind: .secretMisuse,
            decision: .denied,
            subject: record.secret ?? "unknown",
            reason: record.reason,
            workspace: workspace,
            runtime: record.runtime,
            source: "secret-gateway",
            detail: compact([
                "refusal": record.refusal?.code, "method": record.method, "path": record.path, "severity": "high",
            ])
        )
    }

    private static func compact(_ values: [String: String?]) -> [String: String] {
        values.compactMapValues { $0 }
    }
}

extension SecretDelivery {
    public var kind: String {
        switch self {
        case .gateway: "gateway"
        case .environment: "environment"
        case .awsSigV4: "awsSigV4"
        }
    }
}
