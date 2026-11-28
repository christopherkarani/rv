import ArgumentParser
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVIsolation
import RVPolicy
import RVTheme

/// Seams for `rv secrets`: where config lives and how values are read and stored.
struct SecretsEnvironment: Sendable {
    var configDirectory: URL
    var resolver: SecretResolver
    var keychain: SecretKeychainWriter
    var managed: ManagedPolicyState = .none
    var now: @Sendable () -> Date = { Date() }

    static func live(home: HomeDirectory) -> SecretsEnvironment {
        SecretsEnvironment(
            configDirectory: RVPolicyPaths.configDirectory(home: home),
            resolver: .live(home: home.rawValue),
            keychain: .live,
            managed: ManagedRun.installed(home: home)
        )
    }
}

enum SecretsRun {
    struct ListRow: Encodable, Equatable {
        var name: String
        var description: String?
        var source: String
        var provider: String
        var delivery: String
        var upstream: String?
        var baseURLEnv: String?
        var agents: [String]?
        var profiles: [String]
        /// Environment delivery puts the real value in the cage.
        var weaker: Bool
        /// Gateway only: where the placeholder may sit, and allow rules (empty allows any).
        var surfaces: [String]?
        var allow: [String]?
        var expires: String?
        /// Gateway only: how often a running session re-reads the value.
        var refresh: String?
    }

    struct ListReport: Encodable, Equatable {
        var secrets: [ListRow]
        var warnings: [String]
    }

    struct CheckRow: Encodable, Equatable {
        var name: String
        var source: String
        var ok: Bool
        var fingerprint: String?
        var error: String?
    }

    enum Definition: Equatable {
        case gateway(
            upstream: String, baseURLEnv: String, placeholderPrefix: String,
            surfaces: Set<GatewaySurface> = GatewaySurface.defaults, allow: [GatewayAllowance] = [],
            binaries: [String]? = nil)
        case environment
    }

    /// `--expires`: nil keeps what is on file, `none` clears it.
    static func expiry(_ text: String?) -> Result<Date??, CommandFailure> {
        guard let text else { return .success(nil) }
        if text == "none" { return .success(.some(nil)) }
        guard let date = SecretExpiry.parse(text) else {
            return .failure(
                "--expires must be an ISO-8601 date (2026-12-31), a date-time with a zone (2026-12-31T18:00:00Z), or none")
        }
        return .success(.some(date))
    }

    /// `--refresh`: nil keeps what is on file, `none` clears it.
    static func refresh(_ text: String?) -> Result<SecretRefreshInterval??, CommandFailure> {
        guard let text else { return .success(nil) }
        if text == "none" { return .success(.some(nil)) }
        guard let interval = SecretRefreshInterval(text) else {
            return .failure("--refresh must be a whole number of s, m, h, or d from 1m to 30d, such as 15m, or none")
        }
        return .success(.some(interval))
    }

    static let expiryWarningWindow: TimeInterval = 7 * 86_400

    /// A warning for a secret that has expired or expires within a week.
    static func expiryWarning(_ secret: SecretDefinition, now: Date) -> String? {
        guard let expires = secret.expires else { return nil }
        let name = DisplayedText.field(secret.name)
        let date = SecretExpiry.text(expires)
        if expires <= now { return "\(name) expired at \(date); launches that use it fail until it is rotated" }
        guard expires.timeIntervalSince(now) < expiryWarningWindow else { return nil }
        let days = SecretExpiry.daysLeft(expires, now: now)
        let when = days == 0 ? "within a day" : days == 1 ? "in 1 day" : "in \(days) days"
        return "\(name) expires \(when) (\(date)); rotate it with \(CommandVocabulary.Alias.secretsAdd.invocation) \(name) --expires DATE"
    }

    /// `--allow` values: preset names or `METHODS PATH` rules.
    static func allowances(_ texts: [String]) -> Result<[GatewayAllowance], CommandFailure> {
        guard texts.count <= GatewayAllowance.maximumEntries else {
            return .failure("--allow may be given at most \(GatewayAllowance.maximumEntries) times")
        }
        var allow: [GatewayAllowance] = []
        for text in texts {
            guard let allowance = GatewayAllowance(text) else {
                let presets = GatewayAccessPreset.allCases.map(\.rawValue).joined(separator: ", ")
                return .failure(CommandFailure(
                    "--allow must be a preset (\(presets)) or \"METHODS PATH\" such as \"GET,HEAD /repos/**\", "
                        + "not \(DisplayedText.field(text))"))
            }
            allow.append(allowance)
        }
        return .success(allow)
    }

    /// `--surface` values. Nil when none were passed, so the default applies.
    static func surfaces(_ names: [String]) -> Result<Set<GatewaySurface>?, CommandFailure> {
        guard names.isEmpty == false else { return .success(nil) }
        var surfaces: Set<GatewaySurface> = []
        for name in names {
            guard let surface = GatewaySurface(rawValue: name) else {
                return .failure("--surface must be header, query, or path, not \(DisplayedText.field(name))")
            }
            surfaces.insert(surface)
        }
        return .success(surfaces)
    }

    /// Delivery for `rv secrets set`: explicit flags win; otherwise a new
    /// secret with a well-known name inherits its curated gateway and allow
    /// rules (an explicit --placeholder-prefix or --allow still overrides
    /// the curated prefix or rules).
    /// Existing secrets and unknown names resolve to nil, preserving the
    /// established update-value and pass-a-delivery behaviors.
    static func definitionForSet(
        name: String, isNew: Bool, gateway: String?, baseURLEnv: String?,
        placeholderPrefix: String, environment: Bool, surfaces: Set<GatewaySurface>? = nil,
        allow: [GatewayAllowance] = []
    ) -> (definition: Definition?, note: String?) {
        let surfaces = surfaces ?? GatewaySurface.defaults
        if let gateway, let baseURLEnv {
            return (
                .gateway(
                    upstream: gateway, baseURLEnv: baseURLEnv, placeholderPrefix: placeholderPrefix,
                    surfaces: surfaces, allow: allow),
                nil)
        }
        if environment {
            return (.environment, nil)
        }
        guard isNew, let known = KnownSecretDefaults.gateway(for: name) else { return (nil, nil) }
        let prefix = placeholderPrefix.isEmpty ? known.placeholderPrefix : placeholderPrefix
        let scoped = allow.isEmpty ? known.allow : allow
        let definition = Definition.gateway(
            upstream: known.upstream, baseURLEnv: known.baseURLEnv, placeholderPrefix: prefix, surfaces: surfaces,
            allow: scoped)
        var note =
            "Using known defaults for \(DisplayedText.field(name)): gateway \(known.upstream) via $\(known.baseURLEnv).\n"
        if allow.isEmpty {
            note += "Allowed: \(allowText(known.allow.map(\.text))). Change it with \(CommandVocabulary.Command.secrets.invocation) edit \(DisplayedText.field(name)) --allow RULE.\n"
        }
        return (definition, note)
    }

    /// A new well-known name that got no default because the provider
    /// catalog is invalid: say so, rather than the generic "is new" refusal.
    static func brokenCatalogFailure(
        name: String, isNew: Bool, definition: Definition?,
        catalog: Result<ProviderCatalog, ProviderCatalogError> = ProviderCatalog.shipped
    ) -> CommandFailure? {
        guard isNew, definition == nil, let reason = KnownSecretDefaults.catalogFailure(for: name, catalog: catalog)
        else { return nil }
        return CommandFailure(
            "\(reason), so \(DisplayedText.field(name)) has no default; pass --gateway URL --base-url-env VAR, or --environment")
    }

    static func configuration(_ environment: SecretsEnvironment) -> Result<SecretsConfiguration, CommandFailure> {
        SecretsConfiguration.load(configDirectory: environment.configDirectory).mapError { CommandFailure($0.message) }
    }

    /// A secrets.json write failure; one the audit log refused exits as
    /// every refused gate change does.
    static func failure(_ error: SecretsConfigurationError) -> CommandFailure {
        CommandFailure(error.message, exitCode: error == .unrecorded ? ConfigChangeRefusal.exitCode : 1)
    }

    static func profiles(_ environment: SecretsEnvironment) -> [RuntimeResourceProfile] {
        guard case .success(let policy) = RuntimeResourcePolicyStore.load(from: environment.configDirectory) else {
            return []
        }
        return policy.profiles
    }

    static func list(
        _ configuration: SecretsConfiguration, profiles: [RuntimeResourceProfile], now: Date = Date()
    ) -> ListReport {
        let rows = configuration.secrets.map { secret -> ListRow in
            var upstream: String?
            var baseURLEnv: String?
            let scope = gatewayScope(secret.delivery)
            switch secret.delivery {
            case .gateway(let binding):
                upstream = binding.upstream.absoluteString
                baseURLEnv = binding.baseURLEnv
            case .awsSigV4(let binding):
                upstream = binding.upstream.absoluteString
                baseURLEnv = binding.endpointEnv
            case .environment:
                break
            }
            return ListRow(
                name: secret.name,
                description: secret.description,
                source: secret.source.locator,
                provider: secret.source.kind.rawValue,
                delivery: secret.delivery.summary,
                upstream: upstream,
                baseURLEnv: baseURLEnv,
                agents: secret.agents,
                profiles: profiles.filter { $0.secrets.contains(secret.name) }.map(\.id),
                weaker: secret.delivery == .environment,
                surfaces: scope?.surfaces,
                allow: scope?.allow,
                expires: secret.expires.map(SecretExpiry.text),
                refresh: secret.refresh?.text
            )
        }
        var warnings = configuration.secrets.compactMap { expiryWarning($0, now: now) }
        for profile in profiles {
            for name in profile.secrets where configuration.secret(named: name) == nil {
                warnings.append("profile \(profile.id) lists \(name), which secrets.json does not define")
            }
        }
        return ListReport(secrets: rows, warnings: warnings)
    }

    static func listText(_ report: ListReport) -> String {
        guard report.secrets.isEmpty == false || report.warnings.isEmpty == false else {
            // The short form: `rv secrets add --help` keeps the flags.
            return "No secrets configured. Add one with:\n"
                + "\(CommandVocabulary.Glyph.next.rawValue) \(CommandVocabulary.Alias.secretsAdd.invocation) NAME\n"
        }
        let width = report.secrets.map(\.name.count).max() ?? 0
        var lines = report.secrets.map { row -> String in
            var line = row.name.padding(toLength: width, withPad: " ", startingAt: 0)
                + "  \(row.source)  \(row.delivery)"
            line += "  profiles: \(row.profiles.isEmpty ? "-" : row.profiles.joined(separator: ","))"
            if let agents = row.agents { line += "  agents: \(agents.joined(separator: ","))" }
            if let surfaces = row.surfaces, let allow = row.allow {
                line += "  surfaces: \(surfaces.joined(separator: ","))  allow: \(allowText(allow))"
            }
            if let expires = row.expires { line += "  expires: \(expires)" }
            if let refresh = row.refresh { line += "  refresh: \(refresh)" }
            if row.weaker { line += "  [weaker]" }
            return line
        }
        lines += report.warnings.map { "warning: \($0)" }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Surfaces and allow rules of a gateway binding; nil for environment delivery.
    /// An AWS placeholder is only ever the key id in the `Authorization` header.
    static func gatewayScope(_ delivery: SecretDelivery) -> (surfaces: [String], allow: [String])? {
        switch delivery {
        case .gateway(let binding):
            (GatewaySurface.ordered(binding.surfaces).map(\.rawValue), binding.allow.map(\.text))
        case .awsSigV4(let binding): ([GatewaySurface.header.rawValue], binding.allow.map(\.text))
        case .environment: nil
        }
    }

    static func allowText(_ allow: [String]) -> String {
        allow.isEmpty ? "any method and path" : allow.joined(separator: "; ")
    }

    static func check(
        _ configuration: SecretsConfiguration, names: [String], environment: SecretsEnvironment
    ) -> Result<[CheckRow], CommandFailure> {
        let selected: [SecretDefinition]
        if names.isEmpty {
            selected = configuration.secrets
        } else {
            var picked: [SecretDefinition] = []
            for name in names {
                guard let secret = configuration.secret(named: name) else {
                    return .failure("\(DisplayedText.field(name)) is not defined in secrets.json")
                }
                picked.append(secret)
            }
            selected = picked
        }
        let fingerprinter = SecretFingerprinter.load(configDirectory: environment.configDirectory)
        // Check answers "would a launch get this value?": the same release a cage launch runs.
        let release = SecretRelease(resolver: environment.resolver, managed: environment.managed, now: environment.now)
        return .success(selected.map { secret in
            switch release.release([secret], to: .cage) {
            case .success(let released):
                // The gateway audits the access token itself, not the JSON an oauth source resolves to.
                return CheckRow(
                    name: secret.name, source: secret.source.locator, ok: true,
                    fingerprint: released.first.flatMap { fingerprinter?.fingerprint(of: $0.value) }, error: nil)
            case .failure(let refusal):
                return CheckRow(
                    name: secret.name, source: secret.source.locator, ok: false, fingerprint: nil,
                    error: checkError(refusal, secret))
            }
        })
    }

    static func checkError(_ refusal: SecretRefusal, _ secret: SecretDefinition) -> String {
        switch refusal {
        case .policyInvalid(let reason): return "organization policy: \(reason)"
        case .refused(_, let reason):
            switch reason {
            case .organizationPolicy(let rule): return "organization policy: \(rule.message(secret: secret.name))"
            case .expired(let date): return "expired at \(SecretExpiry.text(date))"
            case .resolution(let error): return error.message
            case .unusableToken, .unusableCredentials: return secret.unusableCredentials
            case .gatewayOnly, .unusableEnvironmentValue, .notText, .lineBreak:
                return "cannot be delivered as an environment variable (not UTF-8 text or over 8 KiB)"
            }
        }
    }

    static func checkText(_ rows: [CheckRow]) -> String {
        guard rows.isEmpty == false else { return "No secrets configured.\n" }
        let width = rows.map(\.name.count).max() ?? 0
        return rows.map { row in
            let name = row.name.padding(toLength: width, withPad: " ", startingAt: 0)
            if row.ok {
                return "ok    \(name)  fingerprint \(row.fingerprint ?? "unavailable")  \(row.source)"
            }
            return "FAIL  \(name)  \(row.error ?? "unresolved")  \(row.source)"
        }.joined(separator: "\n") + "\n"
    }

    /// Stores `value` in the Keychain (`rv.secrets`/NAME) and, when the
    /// secret is new, adds its definition. Returns the confirmation text.
    ///
    /// `expires` and `refresh` follow `expiry(_:)` and `refresh(_:)`: nil
    /// keeps what is on file, `.some(nil)` clears it. Unlike delivery, they
    /// may change on an existing secret, since a rotated value often
    /// carries a new expiry.
    static func set(
        name: String, value: Data, definition: Definition?, agents: [String], description: String?,
        environment: SecretsEnvironment, expires: Date?? = nil, refresh: SecretRefreshInterval?? = nil,
        now: Date = Date()
    ) -> Result<String, CommandFailure> {
        guard value.isEmpty == false, value.count <= SecretValue.maximumBytes, value.contains(0) == false else {
            return .failure("the value must be 1 byte to 16 KiB with no NUL bytes")
        }
        if case .some(.some(let date)) = expires, date <= now {
            return .failure(CommandFailure("--expires \(SecretExpiry.text(date)) is already past"))
        }
        let current: SecretsConfiguration
        switch configuration(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): current = loaded
        }
        let source = SecretSource.keychain(service: SecretKeychain.service, account: name)
        var updated = current
        if let existing = current.secret(named: name) {
            guard existing.source == source else {
                return .failure(CommandFailure(
                    "\(DisplayedText.field(name)) reads from \(existing.source.locator); \(CommandVocabulary.Alias.secretsAdd.invocation) only stores values it reads "
                        + "from \(SecretKeychain.service)"))
            }
            // A re-run of the command that defined this secret (say, after its
            // value failed to store) only stores the value, as a bare set does.
            let rerun = definition.map {
                rebuilds(existing, from: $0, agents: agents, description: description, in: current)
            } ?? false
            guard rerun || (definition == nil && agents.isEmpty && description == nil) else {
                return .failure(CommandFailure(
                    "\(DisplayedText.field(name)) is already defined; `\(CommandVocabulary.Alias.secretsAdd.invocation) \(DisplayedText.field(name))` "
                        + "with no flags other than --expires, --refresh or --resource-profile replaces its value; "
                        + "edit secrets.json to change anything else"))
            }
        } else {
            guard let definition else {
                return .failure("\(DisplayedText.field(name)) is new: pass --gateway URL --base-url-env VAR, or --environment")
            }
            switch newDefinition(
                name: name, from: definition, agents: agents, description: description, source: source)
            {
            case .failure(let failure): return .failure(failure)
            case .success(let secret): updated.secrets.append(secret)
            }
        }
        if let index = updated.secrets.firstIndex(where: { $0.name == name }) {
            if let expires { updated.secrets[index].expires = expires }
            if let refresh, let failure = updated.secrets[index].applyRefresh(refresh) { return .failure(failure) }
        }
        if updated != current {
            switch SecretsConfiguration.decode(updated.encoded()) {
            case .failure(let error): return .failure(CommandFailure(error.message))
            case .success(let normalized): updated = normalized
            }
        }
        if let reason = environment.managed.invalidReason {
            return .failure(CommandFailure("organization policy is invalid: \(reason)"))
        }
        if let definition = updated.secret(named: name),
            let reason = SecretOrganizationRules.violation(definition, policy: environment.managed.policy)
        {
            return .failure(CommandFailure("organization policy: \(reason)"))
        }
        let storeFailure = CommandFailure(
            "could not store \(DisplayedText.field(name)) \(SecretKeychainWriter.storeFailureSuffix)")
        if current.secret(named: name) == nil {
            // A new definition is written (and recorded) before its value: a
            // definition the audit log refuses leaves the keychain untouched.
            // If the value then fails to store, the definition resolves
            // whatever the keychain already holds under that name (normally
            // nothing, so launches fail closed) until a retry stores it.
            if case .failure(let error) = updated.write(configDirectory: environment.configDirectory) {
                return .failure(SecretsRun.failure(error))
            }
            guard environment.keychain.store(SecretKeychain.service, name, value) else {
                return .failure(CommandFailure(
                    "\(storeFailure.message); its definition was saved to secrets.json, but the value you gave was not stored: "
                        + "once \(SecretKeychain.storeName) is available, run this command again or "
                        + "`\(CommandVocabulary.Alias.secretsAdd.invocation) \(DisplayedText.field(name))` to store it"))
            }
        } else {
            // An existing secret takes its new value first: a store that
            // fails leaves the old value under its old expiry and refresh,
            // and a definition change the audit log then refuses leaves the
            // new value under the old (never later) expiry.
            guard environment.keychain.store(SecretKeychain.service, name, value) else { return .failure(storeFailure) }
            if updated != current, case .failure(let error) = updated.write(configDirectory: environment.configDirectory) {
                let failure = SecretsRun.failure(error)
                return .failure(CommandFailure(
                    "stored the new value of \(DisplayedText.field(name)), but secrets.json was not updated: "
                        + failure.message, exitCode: failure.exitCode))
            }
        }
        guard let secret = updated.secret(named: name) else { return .failure("\(DisplayedText.field(name)) was not saved") }
        var text = "✓ Stored \(DisplayedText.field(name)) in \(SecretKeychain.storeName) (\(SecretKeychain.service)).\n"
        text += "  \(deliveryLine(secret.delivery))\n"
        let users = profiles(environment).filter { $0.secrets.contains(name) }.map(\.id)
        if users.isEmpty == false {
            text += "  Used by profiles: \(users.joined(separator: ", ")).\n"
        }
        if updated != current, case .gateway(let binding) = secret.delivery, binding.allow.isEmpty {
            text += "note: \(DisplayedText.field(name)) may be used with any method and path on "
                + "\(binding.upstream.host ?? binding.upstream.absoluteString); narrow it with --allow, e.g. --allow read-only.\n"
        }
        return .success(text + nextStep(secret, inProfile: users.isEmpty == false))
    }

    /// The definition `set` adds for a new name from its flags.
    static func newDefinition(
        name: String, from definition: Definition, agents: [String], description: String?, source: SecretSource
    ) -> Result<SecretDefinition, CommandFailure> {
        let delivery: SecretDelivery
        switch definition {
        case .environment:
            delivery = .environment
        case .gateway(let upstream, let baseURLEnv, let prefix, let surfaces, let allow, let binaries):
            guard let url = URL(string: upstream) else { return .failure("--gateway must be an https URL") }
            delivery = .gateway(SecretGatewayBinding(
                upstream: url, baseURLEnv: baseURLEnv, placeholderPrefix: prefix, surfaces: surfaces,
                allow: allow, limits: SecretGatewayLimits(binaries: binaries)))
        }
        return .success(SecretDefinition(
            name: name, description: description, agents: agents.isEmpty ? nil : agents,
            source: source, delivery: delivery))
    }

    /// Whether these flags would define `existing` exactly as it is on file:
    /// the same delivery, agents and description. What the flags never set
    /// on an existing secret (expiry, refresh, type) is taken from the file,
    /// and both sides go through the round trip a write applies.
    static func rebuilds(
        _ existing: SecretDefinition, from definition: Definition, agents: [String], description: String?,
        in current: SecretsConfiguration
    ) -> Bool {
        guard
            case .success(var rebuilt) = newDefinition(
                name: existing.name, from: definition, agents: agents, description: description,
                source: existing.source),
            let index = current.secrets.firstIndex(where: { $0.name == existing.name })
        else { return false }
        rebuilt.type = existing.type
        rebuilt.expires = existing.expires
        do { try rebuilt.setRefresh(existing.refresh) } catch { return false }
        var candidate = current
        candidate.secrets[index] = rebuilt
        guard case .success(let stored) = SecretsConfiguration.decode(current.encoded()),
            case .success(let rerun) = SecretsConfiguration.decode(candidate.encoded())
        else { return false }
        return rerun == stored
    }

    static func remove(name: String, environment: SecretsEnvironment) -> Result<String, CommandFailure> {
        let current: SecretsConfiguration
        switch configuration(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): current = loaded
        }
        let ownSource = SecretSource.keychain(service: SecretKeychain.service, account: name)
        let existing = current.secret(named: name)
        var lines: [String] = []
        // The definition goes first (and is recorded): a write the audit log
        // refuses leaves the value in the keychain.
        if existing != nil {
            var updated = current
            updated.secrets.removeAll { $0.name == name }
            if case .failure(let error) = updated.write(configDirectory: environment.configDirectory) {
                return .failure(SecretsRun.failure(error))
            }
        }
        if existing == nil || existing?.source == ownSource {
            guard environment.keychain.delete(SecretKeychain.service, name) else {
                return .failure(CommandFailure("could not delete \(DisplayedText.field(name)) from \(SecretKeychain.storeName)"))
            }
            lines.append("Deleted \(DisplayedText.field(name)) from \(SecretKeychain.storeName) (\(SecretKeychain.service)).")
        } else if let existing {
            lines.append("Left the value in place at \(existing.source.locator).")
        }
        if existing != nil {
            lines.append("Removed \(DisplayedText.field(name)) from secrets.json.")
        }
        let users = profiles(environment).filter { $0.secrets.contains(name) }.map(\.id)
        if users.isEmpty == false {
            lines.append("warning: profiles \(users.joined(separator: ", ")) still list \(DisplayedText.field(name)); their launches will fail until you remove it.")
        }
        return .success(lines.joined(separator: "\n") + "\n")
    }

    /// Lifts the block rv keeps against an `oauth` secret's refresh token. Touches only the
    /// state file under `<config>/secrets-oauth`; no token is read, sent, or shown.
    static func oauthReset(name: String, environment: SecretsEnvironment) -> Result<String, CommandFailure> {
        let current: SecretsConfiguration
        switch configuration(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): current = loaded
        }
        guard let secret = current.secret(named: name) else {
            return .failure("\(DisplayedText.field(name)) is not defined in secrets.json")
        }
        guard case .oauth(let oauth) = secret.source else {
            return .failure("\(DisplayedText.field(name)) is not an oauth secret")
        }
        guard let item = oauth.refreshToken else {
            return .success("\(DisplayedText.field(name)) uses the client credentials grant; rv keeps no block for it.\n")
        }
        switch OAuthRefreshBlock.clear(item, configDirectory: environment.configDirectory) {
        case nil:
            return .failure("another rv process is refreshing \(DisplayedText.field(name)); try again")
        case false?:
            return .success("No block is recorded for \(DisplayedText.field(name)).\n")
        case true?:
            return .success(
                "Cleared the block on \(DisplayedText.field(name)); the next request sends the refresh token in "
                    + "keychain item \(DisplayedText.field(item.service)) / \(DisplayedText.field(item.account)) again.\n"
                    + "If the issuer rotates refresh tokens and an earlier refresh may have been spent, store a new "
                    + "refresh token there instead; resending a spent one can make the issuer revoke the grant.\n")
        }
    }

    struct ScanReport: Encodable, Equatable {
        var findings: [SecretLeakFinding]
        var skipped: [String]
        /// Files over the scanner's size cap: reported, not read.
        var tooLarge: [String] = []
    }

    static func scan(
        root: URL, configuration: SecretsConfiguration, environment: SecretsEnvironment
    ) -> Result<ScanReport, CommandFailure> {
        let values: [(name: String, value: SecretValue)]
        let skipped: [String]
        switch scannableValues(configuration, environment: environment, skippedPrefix: "") {
        case .failure(let failure): return .failure(failure)
        case .success(let resolved): (values, skipped) = resolved
        }
        let report = SecretLeakScanner.scan(root: root, secrets: values)
        return .success(ScanReport(findings: report.findings, skipped: skipped, tooLarge: report.tooLarge))
    }

    /// Values a leak scan looks for. Organization policy applies first: a
    /// source it forbids is never resolved, and an invalid policy fails. Only
    /// the source rule applies: the scan reads on the host and delivers nothing.
    private static func scannableValues(
        _ configuration: SecretsConfiguration, environment: SecretsEnvironment, skippedPrefix: String
    ) -> Result<(values: [(name: String, value: SecretValue)], skipped: [String]), CommandFailure> {
        if let reason = environment.managed.invalidReason {
            return .failure(CommandFailure("organization policy is invalid: \(reason)"))
        }
        var values: [(name: String, value: SecretValue)] = []
        var skipped: [String] = []
        for secret in configuration.secrets {
            if let reason = SecretOrganizationRules.sourceViolation(secret, policy: environment.managed.policy) {
                skipped.append("\(skippedPrefix)\(secret.name): organization policy: \(reason)")
                continue
            }
            // Scan for the long-lived credentials; resolving would mint, and rotate, a token.
            if case .oauth(let oauth) = secret.source {
                for item in [oauth.refreshToken, oauth.clientSecret].compactMap({ $0 }) {
                    switch environment.resolver.resolve(.keychain(service: item.service, account: item.account)) {
                    case .success(let value): values.append((secret.name, value))
                    case .failure(let error): skipped.append("\(skippedPrefix)\(secret.name): \(error.message)")
                    }
                }
                continue
            }
            switch environment.resolver.resolve(secret.source) {
            case .success(let value):
                guard let parts = secret.credentialParts(value) else {
                    skipped.append("\(skippedPrefix)\(secret.name): \(secret.unusableCredentials)")
                    continue
                }
                values += parts.map { (secret.name, $0) }
            case .failure(let error): skipped.append("\(skippedPrefix)\(secret.name): \(error.message)")
            }
        }
        return .success((values, skipped))
    }

    /// Human refusal when `rv secrets scan` is pointed at a file, not a directory.
    static func scanNotADirectory(_ path: String) -> String {
        "\(DisplayedText.field(path)) is not a directory"
    }

    static func scanText(_ report: ScanReport) -> String {
        var lines = report.findings.map { "\(DisplayedText.field($0.path)):\($0.line)  \($0.secret)" }
        if report.findings.isEmpty { lines.append("No secrets found.") }
        lines += report.tooLarge.map(notScanned)
        lines += report.skipped.map { "could not check \($0)" }
        return lines.joined(separator: "\n") + "\n"
    }

    /// A file the scanner did not read. A warning, not a finding.
    static func notScanned(_ path: String) -> String {
        "not scanned (over \(SecretLeakScanner.maximumFileBytes / 1_048_576) MiB): \(DisplayedText.field(path))"
    }

    struct DescribeRow: Encodable, Equatable {
        var name: String
        var description: String?
        var type: String?
        var delivery: String
        var source: String
        var surfaces: [String]? = nil
        var allow: [String]? = nil
        var expires: String? = nil
        var refresh: String? = nil
    }

    struct DescribeReport: Encodable, Equatable {
        var secrets: [DescribeRow]
        var warnings: [String] = []
    }

    /// Names, descriptions, types, delivery, and gateway scope. No values and no provider locators.
    static func describe(_ configuration: SecretsConfiguration, now: Date = Date()) -> DescribeReport {
        DescribeReport(
            secrets: configuration.secrets.map { secret in
                let scope = gatewayScope(secret.delivery)
                return DescribeRow(
                    name: secret.name, description: secret.description, type: secret.type,
                    delivery: secret.delivery.kind,
                    source: secret.source.kind.rawValue, surfaces: scope?.surfaces, allow: scope?.allow,
                    expires: secret.expires.map(SecretExpiry.text), refresh: secret.refresh?.text)
            },
            warnings: configuration.secrets.compactMap { expiryWarning($0, now: now) })
    }

    /// `rv secrets describe` stdout. Robot mode goes through `robotJSON`
    /// (SEC-002): descriptions and types come from `secrets.json`.
    static func describeOutput(_ report: DescribeReport, robot: Bool) -> String {
        robot ? robotJSON(report) : describeText(report)
    }

    static func describeText(_ report: DescribeReport) -> String {
        guard report.secrets.isEmpty == false else { return "No secrets configured.\n" }
        let rows = report.secrets.map { row in
            var lines = ["\(row.name)  \(row.source)  \(row.delivery)"]
            if let surfaces = row.surfaces, let allow = row.allow {
                lines.append("  surfaces: \(surfaces.joined(separator: ","))")
                lines.append("  allow: \(allowText(allow))")
            }
            if let expires = row.expires { lines.append("  expires: \(expires)") }
            if let refresh = row.refresh { lines.append("  refresh: \(refresh)") }
            if let type = row.type { lines.append("  type: \(type)") }
            if let description = row.description { lines.append("  \(description)") }
            return lines.joined(separator: "\n")
        }
        return (rows + report.warnings.map { "warning: \($0)" }).joined(separator: "\n") + "\n"
    }

    /// A varlock import read and checked, before anything is written.
    struct VarlockImport {
        /// Notes, skips, and one `import` line per fresh secret.
        var lines: [String]
        /// Every secret the schema maps that is defined or about to be; a profile wires all of them.
        var names: [String]
        var fresh: [SecretDefinition]
        var current: SecretsConfiguration
    }

    static func planVarlockImport(path: URL, environment: SecretsEnvironment) -> Result<VarlockImport, CommandFailure> {
        guard let data = try? Data(contentsOf: path), data.count <= VarlockSchema.maximumBytes else {
            return .failure("could not read \(path.path) (limit 1 MiB)")
        }
        guard let text = String(data: data, encoding: .utf8) else { return .failure("\(path.path) is not UTF-8") }
        let imported: VarlockImportPlan
        switch VarlockSchema.plan(text) {
        case .failure(let error): return .failure(CommandFailure(error.message))
        case .success(let plan): imported = plan
        }
        let current: SecretsConfiguration
        switch configuration(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): current = loaded
        }
        var lines = imported.notes
        // secrets.json refuses two secrets setting one variable, so check the merged set.
        var exported = Set(current.secrets.flatMap(\.exportedVariables))
        var fresh: [SecretDefinition] = []
        var names: [String] = []
        for secret in imported.secrets {
            if current.secret(named: secret.name) != nil {
                lines.append("skip \(secret.name): secrets.json already defines it")
                names.append(secret.name)
                continue
            }
            if let taken = secret.exportedVariables.first(where: exported.contains) {
                lines.append("skip \(secret.name): secrets.json or another imported secret already sets $\(taken)")
                continue
            }
            exported.formUnion(secret.exportedVariables)
            lines.append(importLine(secret))
            fresh.append(secret)
            names.append(secret.name)
        }
        return .success(VarlockImport(lines: lines, names: names, fresh: fresh, current: current))
    }

    /// Names where the value comes from and where it goes, never the value.
    /// A schema-supplied Vault server is named, since rv sends a Vault token there.
    static func importLine(_ secret: SecretDefinition) -> String {
        "import \(secret.name): provider \(secret.source.kind.rawValue), delivery \(secret.delivery.summary)"
            + (secret.type.map { ", type \($0)" } ?? "")
            + (vaultServer(secret.source).map { ", Vault server \($0)" } ?? "")
    }

    static func vaultServer(_ source: SecretSource) -> String? {
        guard case .vault(_, _, let address?) = source, let host = address.host else { return nil }
        return DisplayedText.field(host + (address.port.map { ":\($0)" } ?? ""))
    }

    /// Writes the fresh secrets of a planned import, after org policy allows each.
    static func commitVarlockImport(
        _ pending: VarlockImport, environment: SecretsEnvironment
    ) -> Result<String, CommandFailure> {
        guard pending.fresh.isEmpty == false else {
            return .success((pending.lines + ["nothing to import"]).joined(separator: "\n") + "\n")
        }
        if let reason = environment.managed.invalidReason {
            return .failure("organization policy is invalid: \(reason); nothing imported")
        }
        for secret in pending.fresh {
            if let reason = SecretOrganizationRules.violation(secret, policy: environment.managed.policy) {
                return .failure("organization policy: \(reason); nothing imported")
            }
        }
        var updated = pending.current
        updated.secrets += pending.fresh
        switch updated.write(configDirectory: environment.configDirectory) {
        case .failure(let error): return .failure(SecretsRun.failure(error))
        case .success:
            let count = pending.fresh.count
            let lines = pending.lines + ["wrote secrets.json (\(count) \(count == 1 ? "secret" : "secrets"))"]
            return .success(lines.joined(separator: "\n") + "\n")
        }
    }

    /// `rv secrets import --varlock`. With `profile`, every schema name is
    /// also wired into that existing profile, as `rv init --varlock` does.
    static func importVarlock(
        path: URL, dryRun: Bool, profile: String? = nil, environment: SecretsEnvironment
    ) -> Result<String, CommandFailure> {
        if let profile, dryRun == false,
            SecretsRun.profiles(environment).contains(where: { $0.id == profile }) == false
        {
            return .failure("profile \(DisplayedText.field(profile)) does not exist; run `rv init` to create it")
        }
        let pending: VarlockImport
        switch planVarlockImport(path: path, environment: environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let planned): pending = planned
        }
        if dryRun {
            let tail = pending.fresh.isEmpty ? "nothing to import" : "dry run: nothing written"
            return .success((pending.lines + [tail]).joined(separator: "\n") + "\n")
        }
        var text: String
        switch commitVarlockImport(pending, environment: environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let written): text = written
        }
        guard let profile, pending.names.isEmpty == false else { return .success(text) }
        var wired: [String] = []
        for name in pending.names {
            switch InitRun.attachSecret(name, profileID: profile, configDirectory: environment.configDirectory) {
            case .failure(let failure):
                return .success(text + "warning: imported but not wired into profile \(DisplayedText.field(profile)): \(failure.message)\n")
            case .success(true): wired.append(name)
            case .success(false): break
            }
        }
        if wired.isEmpty == false {
            text += "wired \(wired.joined(separator: ", ")) into profile \(DisplayedText.field(profile))\n"
        }
        return .success(text)
    }

    static func hookRun(
        workTree: URL, environment: SecretsEnvironment, palette: Palette = colorOffPalette
    ) -> Result<(text: String, failed: Bool), CommandFailure> {
        let configuration: SecretsConfiguration
        switch self.configuration(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): configuration = loaded
        }
        let values: [(name: String, value: SecretValue)]
        let skipped: [String]
        switch scannableValues(configuration, environment: environment, skippedPrefix: "could not check ") {
        case .failure(let failure): return .failure(failure)
        case .success(let resolved): (values, skipped) = resolved
        }
        let report: SecretLeakReport
        switch SecretGitHook.scan(workTree: workTree, secrets: values) {
        case .failure(let reason): return .failure(CommandFailure(reason.message))
        case .success(let found): report = found
        }
        let findings = report.findings
        // `✕ path:line  rule` per finding (never the value), the fix last,
        // never the off switch: whoever commits may be an agent.
        let stopped = paint(CommandVocabulary.Glyph.stopped.rawValue, palette.deny, palette)
        var lines = findings.map { "\(stopped) \(DisplayedText.field($0.path)):\($0.line)  \($0.secret)" }
        let gaps = report.tooLarge.isEmpty == false || skipped.isEmpty == false
        if findings.isEmpty {
            lines.append(gaps ? "No secrets in the staged files that were scanned." : "No secrets in staged files.")
        }
        lines += report.tooLarge.map(notScanned)
        lines += skipped
        if gaps { lines.append(hookGapSummary(files: report.tooLarge.count, secrets: skipped.count)) }
        let next = paint(CommandVocabulary.Glyph.next.rawValue, palette.trace, palette)
        lines += hookNextSteps(findings, defined: Set(configuration.secrets.map(\.name))).map { "\(next) \($0)" }
        return .success((lines.joined(separator: "\n") + "\n", findings.isEmpty == false))
    }

    /// Colour only the glyph, as the policy refusals do; off palettes pass the text through.
    static func paint(_ text: String, _ ink: String, _ palette: Palette) -> String {
        palette.colorsEnabled && ink.isEmpty == false ? ink + text + palette.reset : text
    }

    /// The hook's last lines, before their `→`, one per distinct name, in finding order. A
    /// defined secret's value is already in rv: use it through rv run. A
    /// token pattern names the variable its issuer's SDKs read, when there
    /// is one, and is moved into rv.
    static func hookNextSteps(_ findings: [SecretLeakFinding], defined: Set<String>) -> [String] {
        var seen: Set<String> = []
        return findings.compactMap { finding in
            let line = defined.contains(finding.secret)
                ? "use it: rv run --secret \(DisplayedText.field(finding.secret)) -- <command>"
                : "move it: \(CommandVocabulary.Alias.secretsAdd.invocation) \(patternSecretNames[finding.secret] ?? "NAME")"
            return seen.insert(line).inserted ? line : nil
        }
    }

    /// Pattern rule ids (`SecretPatternRules`) and the name a key of that
    /// kind usually goes by.
    static let patternSecretNames: [String: String] = [
        "aws-access-key-id": "AWS_ACCESS_KEY_ID",
        "github-token": "GITHUB_TOKEN",
        "slack-token": "SLACK_TOKEN",
        "stripe-secret-key": "STRIPE_SECRET_KEY",
        "anthropic-api-key": "ANTHROPIC_API_KEY",
        "openai-api-key": "OPENAI_API_KEY",
        "google-api-key": "GOOGLE_API_KEY",
    ]

    /// The hook lets a commit through past files it could not read and
    /// secrets it could not resolve; this line says so in one place.
    static func hookGapSummary(files: Int, secrets: Int) -> String {
        var parts: [String] = []
        if files > 0 { parts.append("\(files) \(files == 1 ? "file" : "files") not scanned") }
        if secrets > 0 { parts.append("\(secrets) \(secrets == 1 ? "secret" : "secrets") not checked") }
        return "warning: " + parts.joined(separator: ", ") + "; the commit is not blocked for these"
    }

    static func rvPath() -> String {
        let invoked = CommandLine.arguments.first ?? "rv"
        if invoked.contains("/") { return URL(fileURLWithPath: invoked).standardizedFileURL.path }
        for directory in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent(invoked).path
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return invoked
    }

    /// One-line adapter over the robot-JSON module, kept at its
    /// pre-module non-throwing shape for `LoginCommand`'s call sites.
    /// `rv secrets` surfaces call `RobotJSON.encode` directly so an
    /// encode failure is a thrown command failure (REQ-T7); this
    /// adapter's fallback preserves the old bytes on a failure arm
    /// its plain Codable payloads cannot reach.
    static func robotJSON<T: Encodable>(_ value: T) -> String {
        (try? RobotJSON.encode(value, options: .pretty)) ?? "{}\n"
    }

    /// One plain line on where the value goes, for the `set` success text.
    static func deliveryLine(_ delivery: SecretDelivery) -> String {
        // The delivery summary (`gateway → api.openai.com via
        // $OPENAI_BASE_URL`) names the variable a command reads.
        switch delivery {
        case .gateway, .awsSigV4:
            "Delivery: \(delivery.summary); commands get a stand-in, never the value."
        case .environment:
            "Delivery: \(delivery.summary), weaker than a stand-in."
        }
    }

    /// The last line of `set`: how to use the secret, ready to copy. `rv
    /// run` stages gateway and AWS secrets with no agents filter; any other
    /// is used through a runtime profile.
    static func nextStep(_ secret: SecretDefinition, inProfile: Bool) -> String {
        let name = DisplayedText.field(secret.name)
        if runsWithRVRun(secret) { return "→ rv run --secret \(name) -- <command>\n" }
        return inProfile ? "" : profileStep(name)
    }

    static func profileStep(_ displayedName: String) -> String {
        "→ add \"\(displayedName)\" to a profile's \"secrets\" in runtime-resources.json\n"
    }

    /// What `rv run --secret` accepts: a stand-in delivery and no agents filter.
    static func runsWithRVRun(_ secret: SecretDefinition) -> Bool {
        if case .environment = secret.delivery { return false }
        return (secret.agents ?? []).isEmpty
    }

    /// `text` with `lines` put before its last line, the next step, which
    /// stays last.
    static func insertingBeforeNextStep(_ lines: String, into text: String) -> String {
        guard lines.isEmpty == false, let range = text.range(of: "\n→ ", options: .backwards) else {
            return text + lines
        }
        let split = text.index(after: range.lowerBound)
        return String(text[..<split]) + lines + String(text[split...])
    }

    /// The secret value: hidden prompt on a terminal, otherwise all of stdin
    /// minus trailing newlines.
    static func readValue(name: String, stdinIsTTY: Bool) -> Data? {
        if stdinIsTTY {
            #if canImport(Darwin)
            var buffer = [CChar](repeating: 0, count: SecretValue.maximumBytes + 2)
            guard readpassphrase("Value for \(name): ", &buffer, buffer.count, RPP_ECHO_OFF | RPP_REQUIRE_TTY) != nil
            else { return nil }
            let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            for index in buffer.indices { buffer[index] = 0 }
            return Data(bytes)
            #else
            // No readpassphrase off macOS: the same hidden prompt on /dev/tty.
            switch HiddenLinePrompt.readFromTerminal(prompt: "Value for \(name): ", maximumBytes: SecretValue.maximumBytes) {
            case .line(let data): return data
            case .cancelled, .unavailable: return nil
            }
            #endif
        }
        var data = FileHandle.standardInput.readDataToEndOfFile()
        while let last = data.last, last == 10 || last == 13 { data.removeLast() }
        return data
    }
}

struct Secrets: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "secrets",
        abstract: "Manage secrets agents use through placeholders.",
        subcommands: [
            SecretsList.self, SecretsCheck.self, SecretsSet.self, SecretsEdit.self, SecretsRemove.self,
            SecretsOAuthReset.self,
            SecretsScan.self,
            SecretsDescribe.self, SecretsImport.self, SecretsHook.self, SecretsProviders.self,
        ],
        defaultSubcommand: SecretsList.self
    )
}

struct SecretsList: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list", abstract: "List configured secrets, their sources, and how agents receive them.")

    @OptionGroup var format: FormatFlags

    func run() throws {
        let ctx = CommandContext.current(command: "secrets list", format: format)
        let environment = SecretsEnvironment.live(home: try ctx.requireHome())
        switch SecretsRun.configuration(environment) {
        case .failure(let failure):
            try ctx.fail("rv secrets list: \(failure.message)\n")
        case .success(let configuration):
            let report = SecretsRun.list(configuration, profiles: SecretsRun.profiles(environment))
            ctx.writeStdout(
                ctx.explicitRobot
                    ? try RobotJSON.encode(report, options: .pretty)
                    : SecretsRun.listText(report))
        }
    }
}

struct SecretsCheck: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "check", abstract: "Resolve secrets from their providers and show fingerprints, never values.")

    @Argument(help: "Secret names. Default: all.") var names: [String] = []
    @OptionGroup var format: FormatFlags

    func run() throws {
        let ctx = CommandContext.current(command: "secrets check", format: format)
        let environment = SecretsEnvironment.live(home: try ctx.requireHome())
        let rows: [SecretsRun.CheckRow]
        switch SecretsRun.configuration(environment).flatMap({
            SecretsRun.check($0, names: names, environment: environment)
        }) {
        case .failure(let failure): try ctx.fail("rv secrets check: \(failure.message)\n")
        case .success(let checked): rows = checked
        }
        let text = ctx.explicitRobot
            ? try RobotJSON.encode(rows, options: .pretty)
            : SecretsRun.checkText(rows)
        if rows.allSatisfy(\.ok) {
            ctx.writeStdout(text)
        } else {
            try ctx.emit(stdout: text, exitCode: 1)
        }
    }
}

struct SecretsSet: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Store a secret value in the Keychain (Linux: the Secret Service keyring); define it on first use.",
        discussion: """
            The value is read from a hidden prompt, or from stdin when piped. Well-known names
            (OPENAI_API_KEY, ANTHROPIC_API_KEY, STRIPE_SECRET_KEY, GITHUB_TOKEN, GH_TOKEN) default
            to their gateway; anything else needs a delivery:
              rv secrets add OPENAI_API_KEY --resource-profile main
              rv secrets add ACME_KEY --gateway https://api.acme.com --base-url-env ACME_BASE_URL
            --provider expands a profile from `rv secrets providers` into upstream and allow
            rules; --allow and --surface may only narrow it:
              rv secrets add GITHUB_TOKEN --provider github
              rv secrets add GITHUB_TOKEN --provider github --allow "GET /repos/**"
              printf %s "$TOKEN" | rv secrets add GH_TOKEN --environment
            Setting a new value reaches running sessions that use the gateway on their next
            request. Environment-delivered values only change for new sessions.
              rv secrets add GITHUB_TOKEN --expires 2027-01-31
            Then run a command with it; the command gets a stand-in, never the value:
              rv run --secret OPENAI_API_KEY -- codex
            """
    )

    @Argument(help: "Environment variable name the agent sees.") var name: String
    @Option(help: "https upstream the gateway may send this secret to.") var gateway: String?
    @Option(help: "Provider profile to expand: an id, or id:endpoint (see `rv secrets providers`).")
    var provider: String?
    @Option(name: .customLong("base-url-env"), help: "Variable that receives the gateway base URL.")
    var baseURLEnv: String?
    @Option(name: .customLong("placeholder-prefix"), help: "Prefix kept on the placeholder (for SDK format checks).")
    var placeholderPrefix: String = ""
    @Option(
        name: .customLong("surface"),
        help: "Where the placeholder may be swapped: header, query, or path (repeatable; default header).")
    var surfaces: [String] = []
    @Option(
        name: .customLong("allow"),
        help: "Allowed method and path: a preset (read-only, github-clone, github-read) or \"GET,HEAD /repos/**\" (repeatable; default any).")
    var allow: [String] = []
    @Flag(help: "Put the real value in the cage environment instead (weaker).") var environment = false
    @Option(name: .customLong("agent"), help: "Only stage for this agent tag (repeatable).") var agents: [String] = []
    @Option(help: "Short description.") var description: String?
    @Option(name: .customLong("resource-profile"), help: "Wire the secret into this runtime profile (see `rv init`).")
    var profile: String?
    @Option(help: "When the value stops being delivered: 2026-12-31 or 2026-12-31T18:00:00Z, or none to clear.")
    var expires: String?
    @Option(help: "Gateway only: re-read the value this often in running sessions, e.g. 15m (min 1m), or none.")
    var refresh: String?

    func validate() throws {
        if [environment, gateway != nil, provider != nil].filter({ $0 }).count > 1 {
            throw ValidationError("pass one of --gateway, --provider, or --environment")
        }
        if gateway != nil, baseURLEnv == nil { throw ValidationError("--gateway needs --base-url-env") }
        if gateway == nil, provider == nil, baseURLEnv != nil {
            throw ValidationError("--base-url-env needs --gateway or --provider")
        }
        if environment, surfaces.isEmpty == false { throw ValidationError("--surface applies to gateway delivery") }
        if case .failure(let failure) = SecretsRun.surfaces(surfaces) { throw ValidationError(failure.message) }
        if environment, allow.isEmpty == false { throw ValidationError("--allow applies to gateway delivery") }
        if case .failure(let failure) = SecretsRun.allowances(allow) { throw ValidationError(failure.message) }
        if case .failure(let failure) = SecretsRun.expiry(expires) { throw ValidationError(failure.message) }
        if case .failure(let failure) = SecretsRun.refresh(refresh) { throw ValidationError(failure.message) }
        if environment, refresh != nil, refresh != "none" {
            throw ValidationError("--refresh applies to gateway delivery; an environment value cannot change after launch")
        }
    }

    func run() throws {
        let ctx = CommandContext.current(command: "secrets set", json: false, robot: false, plain: true, noColor: true)
        let environment = SecretsEnvironment.live(home: try ctx.requireHome())
        let configuration: SecretsConfiguration
        switch SecretsRun.configuration(environment) {
        case .failure(let failure): try ctx.fail("rv secrets set: \(failure.message)\n")
        case .success(let loaded): configuration = loaded
        }
        let isNew = configuration.secret(named: name) == nil
        // Flags that describe a definition still expand a well-known name's
        // defaults on an existing secret, so the command that defined it can
        // be run again to store its value; `set` refuses any other definition.
        let describesDefinition = agents.isEmpty == false || description != nil || surfaces.isEmpty == false
            || allow.isEmpty == false || placeholderPrefix.isEmpty == false
        let resolved: (definition: SecretsRun.Definition?, note: String?)
        if let provider {
            switch SecretsRun.definitionForProvider(
                provider, name: name, baseURLEnv: baseURLEnv, placeholderPrefix: placeholderPrefix,
                surfaces: try SecretsRun.surfaces(surfaces).get(), allow: try SecretsRun.allowances(allow).get())
            {
            case .failure(let failure): try ctx.fail("rv secrets set: \(failure.message)\n")
            case .success(let expanded): resolved = (expanded.definition, expanded.note)
            }
        } else {
            resolved = SecretsRun.definitionForSet(
                name: name, isNew: isNew || describesDefinition, gateway: gateway, baseURLEnv: baseURLEnv,
                placeholderPrefix: placeholderPrefix, environment: self.environment,
                surfaces: try? SecretsRun.surfaces(surfaces).get(),
                allow: (try? SecretsRun.allowances(allow).get()) ?? [])
        }
        let definition = resolved.definition
        if let failure = SecretsRun.brokenCatalogFailure(name: name, isNew: isNew, definition: definition) {
            try ctx.fail("rv secrets set: \(failure.message)\n")
        }
        if let redirect = SecretsEditRun.setRedirect(
            name: name, allow: allow, configuration: configuration, definition: definition, agents: agents,
            description: description)
        {
            try ctx.fail(redirect)
        }
        if surfaces.isEmpty == false || allow.isEmpty == false, definition == nil, isNew == false {
            try ctx.fail(
                "rv secrets set: \(DisplayedText.field(name)) is already defined; `\(CommandVocabulary.Alias.secretsAdd.invocation) \(DisplayedText.field(name))` "
                    + "with no flags other than --expires, --refresh or --resource-profile replaces its value; "
                    + "edit secrets.json to change its surfaces or allow rules\n")
        }
        let inferredNote = resolved.note
        if let profile {
            switch RuntimeResourcePolicyStore.load(from: environment.configDirectory) {
            case .failure(let error):
                try ctx.fail("rv secrets set: \(RuntimeResourcePolicyFile.message(error))\n")
            case .success(let policy):
                if policy.profiles.contains(where: { $0.id == profile }) == false {
                    try ctx.fail(
                        "rv secrets set: profile \(DisplayedText.field(profile)) does not exist; run `rv init` to create it\n")
                }
            }
        }
        guard let value = SecretsRun.readValue(name: name, stdinIsTTY: isatty(STDIN_FILENO) == 1) else {
            try ctx.fail("rv secrets set: no value read\n")
        }
        switch SecretsRun.set(
            name: name, value: value, definition: definition, agents: agents, description: description,
            environment: environment, expires: try? SecretsRun.expiry(expires).get(),
            refresh: try? SecretsRun.refresh(refresh).get())
        {
        case .failure(let failure): try ctx.fail("rv secrets set: \(failure.message)\n", exitCode: failure.exitCode)
        case .success(var text):
            // Only a new secret's definition is written; a re-run applies no defaults.
            if isNew, let inferredNote { text = inferredNote + text }
            var wiring = ""
            if let profile {
                switch InitRun.attachSecret(
                    name, profileID: profile, configDirectory: environment.configDirectory)
                {
                case .failure(let failure):
                    wiring += "warning: stored but not wired into profile \(DisplayedText.field(profile)): \(failure.message)\n"
                case .success(true):
                    text = text.replacingOccurrences(of: SecretsRun.profileStep(DisplayedText.field(name)), with: "")
                    wiring += "Wired \(DisplayedText.field(name)) into profile \(DisplayedText.field(profile)).\n"
                case .success(false):
                    break
                }
            }
            ctx.writeStdout(SecretsRun.insertingBeforeNextStep(wiring, into: text))
        }
    }
}

struct SecretsRemove: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "remove", abstract: "Delete a secret's definition and its rv-stored Keychain value.")

    @Argument var name: String

    func run() throws {
        let ctx = CommandContext.current(command: "secrets remove", json: false, robot: false, plain: true, noColor: true)
        if let typo = SecretsRemoveCheck.refusal(name: name, environment: .live(home: try ctx.requireHome())) {
            try ctx.fail(typo, exitCode: KeyNames.notFoundExitCode)
        }
        switch SecretsRun.remove(name: name, environment: .live(home: try ctx.requireHome())) {
        case .failure(let failure): try ctx.fail("rv secrets remove: \(failure.message)\n", exitCode: failure.exitCode)
        case .success(let text): ctx.writeStdout(text)
        }
    }
}

struct SecretsOAuthReset: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "oauth-reset",
        abstract: "Lift the block on an oauth secret's refresh token so rv sends it again. Touches no token.")

    @Argument var name: String

    func run() throws {
        let ctx = CommandContext.current(command: "secrets oauth-reset", json: false, robot: false, plain: true, noColor: true)
        switch SecretsRun.oauthReset(name: name, environment: .live(home: try ctx.requireHome())) {
        case .failure(let failure): try ctx.fail("rv secrets oauth-reset: \(failure.message)\n")
        case .success(let text): ctx.writeStdout(text)
        }
    }
}

struct SecretsScan: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "scan",
        abstract: "Find secret values rv can resolve and known token patterns in a tree (exits 1 on findings).")

    @Argument(help: "Directory to scan. Default: current directory.") var path: String?
    @OptionGroup var format: FormatFlags

    func run() throws {
        let ctx = CommandContext.current(command: "secrets scan", format: format)
        let environment = SecretsEnvironment.live(home: try ctx.requireHome())
        let root = URL(fileURLWithPath: path ?? FileManager.default.currentDirectoryPath, isDirectory: true)
            .standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            try ctx.fail("rv secrets scan: \(SecretsRun.scanNotADirectory(root.path))\n")
        }
        let configuration: SecretsConfiguration
        switch SecretsRun.configuration(environment) {
        case .failure(let failure): try ctx.fail("rv secrets scan: \(failure.message)\n")
        case .success(let loaded): configuration = loaded
        }
        let report: SecretsRun.ScanReport
        switch SecretsRun.scan(root: root, configuration: configuration, environment: environment) {
        case .failure(let failure): try ctx.fail("rv secrets scan: \(failure.message)\n")
        case .success(let scanned): report = scanned
        }
        let text = ctx.explicitRobot
            ? try RobotJSON.encode(report, options: .pretty)
            : SecretsRun.scanText(report)
        if report.findings.isEmpty {
            ctx.writeStdout(text)
        } else {
            try ctx.emit(stdout: text, exitCode: 1)
        }
    }
}

struct SecretsDescribe: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "describe",
        abstract: "Show secret names, descriptions, types, and delivery. Never values.")

    @OptionGroup var format: FormatFlags

    func run() throws {
        let ctx = CommandContext.current(command: "secrets describe", format: format)
        let environment = SecretsEnvironment.live(home: try ctx.requireHome())
        switch SecretsRun.configuration(environment) {
        case .failure(let failure): try ctx.fail("rv secrets describe: \(failure.message)\n")
        case .success(let configuration):
            ctx.writeStdout(SecretsRun.describeOutput(SecretsRun.describe(configuration), robot: ctx.explicitRobot))
        }
    }
}

struct SecretsImport: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "import",
        abstract: "Add secrets from a Varlock .env.schema. Literal values are not copied.")

    @Option(name: .customLong("varlock"), help: "Path to a .env.schema file.") var varlock: String
    @Flag(name: .customLong("dry-run"), help: "Show what would be imported.") var dryRun = false
    @Option(name: .customLong("resource-profile"), help: "Also wire every schema secret into this existing profile.")
    var profile: String?

    func run() throws {
        let ctx = CommandContext.current(command: "secrets import", json: false, robot: false, plain: true, noColor: true)
        let environment = SecretsEnvironment.live(home: try ctx.requireHome())
        let path = URL(fileURLWithPath: varlock).standardizedFileURL
        switch SecretsRun.importVarlock(path: path, dryRun: dryRun, profile: profile, environment: environment) {
        case .failure(let failure): try ctx.fail("rv secrets import: \(failure.message)\n", exitCode: failure.exitCode)
        case .success(let text): ctx.writeStdout(text)
        }
    }
}

struct SecretsHook: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "hook",
        abstract: "Git pre-commit hook that scans staged content for secret values and token patterns.",
        subcommands: [SecretsHookInstall.self, SecretsHookUninstall.self, SecretsHookRun.self])
}

struct SecretsHookInstall: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "install", abstract: "Add rv's block to this repository's pre-commit hook. Safe to run again.")

    func run() throws {
        let ctx = CommandContext.current(command: "secrets hook install", json: false, robot: false, plain: true, noColor: true)
        let workTree = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        switch SecretGitHook.install(workTree: workTree, rvPath: SecretsRun.rvPath()) {
        case .failure(let error): try ctx.fail("rv secrets hook install: \(error.message)\n")
        case .success(let text): ctx.writeStdout(text)
        }
    }
}

struct SecretsHookUninstall: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "uninstall", abstract: "Remove rv's block from the pre-commit hook, leaving the rest.")

    func run() throws {
        let ctx = CommandContext.current(command: "secrets hook uninstall", json: false, robot: false, plain: true, noColor: true)
        let workTree = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        switch SecretGitHook.uninstall(workTree: workTree) {
        case .failure(let error): try ctx.fail("rv secrets hook uninstall: \(error.message)\n")
        case .success(let text): ctx.writeStdout(text)
        }
    }
}

struct SecretsHookRun: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run", abstract: "Scan staged files. The installed hook runs this.")

    func run() throws {
        // The same text either way; the glyphs are coloured only on a terminal
        // (git hands the hook the committer's stderr as stdout), never when
        // piped, in CI, under NO_COLOR or TERM=dumb. `plain` would forbid colour.
        let ctx = CommandContext.current(command: "secrets hook run", json: false, robot: false, plain: false, noColor: false)
        let palette: Palette
        switch ctx.appearance {
        case .pretty(let value): palette = value
        case .robot: palette = colorOffPalette
        }
        // The store is the real user's, from the passwd entry: a commit run
        // with HOME pointed elsewhere must not swap in an empty store.
        let environment = SecretsEnvironment.live(home: try Self.passwdHome() ?? ctx.requireHome())
        let workTree = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        switch SecretsRun.hookRun(workTree: workTree, environment: environment, palette: palette) {
        case .failure(let failure): try ctx.fail("rv secrets hook run: \(failure.message)\n")
        case .success(let result):
            if result.failed { try ctx.emit(stdout: result.text, exitCode: 1) }
            else { ctx.writeStdout(result.text) }
        }
    }

    /// The home directory in the real user's passwd entry, never HOME.
    static func passwdHome() -> HomeDirectory? {
        guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else { return nil }
        let home = String(cString: directory)
        guard home.hasPrefix("/") else { return nil }
        return HomeDirectory(validating: home)
    }
}

struct CommandFailure: Error, Equatable, ExpressibleByStringInterpolation {
    let message: String
    /// 1, or `ConfigChangeRefusal.exitCode` when the audit log refused the change.
    var exitCode: Int32 = 1

    init(_ message: String, exitCode: Int32 = 1) {
        self.message = message
        self.exitCode = exitCode
    }

    init(stringLiteral value: String) {
        message = value
    }
}
