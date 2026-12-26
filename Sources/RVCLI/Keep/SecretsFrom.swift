import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVPolicy
import RVSecrets

/// `rv secrets set NAME --from <ref>` (v6, "Any vault, one flag"): define
/// a secret whose value stays in a vault. rv reads it once to check it
/// (the same read `rv run` makes), makes the provider's one live call when
/// it knows one, and only then writes the definition. No value is stored
/// by rv, printed or logged. `platform://` has no value to read: the live
/// call goes out with the stand-in, so it says whether the platform puts
/// the key in.
enum SecretsFromRun {
    /// `--from` is parsed before anything runs; a malformed reference is one line on why.
    static func validate(from: String?, agents: [String], profile: String?, expires: String?, refresh: String?) throws {
        guard let from else { return }
        if case .failure(let failure) = VaultReference.parse(from) { throw ValidationError(failure.message) }
        if agents.isEmpty == false || profile != nil || expires != nil || refresh != nil {
            throw ValidationError("--from takes no --agent, --resource-profile, --expires or --refresh")
        }
    }

    /// `rv secrets set NAME --from …`: print the result and exit.
    static func finish(
        _ ctx: CommandContext, name: String, from: String, definition: SecretsRun.Definition?, description: String?,
        environment: SecretsEnvironment
    ) async throws -> Never {
        let outcome = await run(
            name: name, reference: from, definition: definition, description: description, environment: environment,
            checker: .live, owner: .live)
        if outcome.code == 0 { try ctx.emit(stdout: outcome.text, exitCode: 0) }
        try ctx.fail(outcome.text, exitCode: outcome.code)
    }

    static func run(
        name: String, reference: String, definition flagDefinition: SecretsRun.Definition?, description: String?,
        environment: SecretsEnvironment, checker: KeyChecker, owner: KeepOwnerCheck
    ) async -> KeepRun.Outcome {
        func refuse(_ text: String) -> KeepRun.Outcome { KeepRun.Outcome(text: text, code: 1) }
        let field = DisplayedText.field(name)
        let source: SecretSource
        switch VaultReference.parse(reference) {
        case .failure(let failure): return refuse("✕ \(failure.message) · nothing saved\n")
        case .success(let parsed): source = parsed
        }
        let current: SecretsConfiguration
        switch SecretsRun.configuration(environment) {
        case .failure(let failure): return refuse("✕ \(failure.message)\n")
        case .success(let loaded): current = loaded
        }
        if current.secret(named: name) != nil {
            return refuse("✕ \(field) is already defined; --from defines a new secret · nothing saved\n> Remove it first: rv secrets remove \(field)\n")
        }
        // Organization policy admits the reference before anything is read,
        // checked live or asked of the owner. The delivery rule waits for the
        // definition, below; the source rule cannot.
        if let reason = environment.managed.invalidReason {
            return refuse("✕ organization policy is invalid: \(reason) · nothing saved\n")
        }
        if let rule = SecretOrganizationRules.sourceRule(source, policy: environment.managed.policy) {
            return refuse("✕ organization policy: \(rule.message(secret: field)) · nothing saved\n")
        }
        let store = VaultReference.storeName(source)
        // The owner, by Touch ID or the login password, before rv reads the
        // vault: an agent past the guard must not bind a value it cannot
        // read itself to a gateway of its choosing.
        let approval: OwnerApproval
        let request = source.isHeldByPlatform
            ? "let rv use the \(field) that \(store) adds" : "keep \(field) in rv, read from \(store)"
        switch await owner.confirm(UserPresence.ownerSummary(request)) {
        case .approved(let given): approval = given
        case .refused(let why):
            return KeepRun.Outcome(text: "✕ \(why) · nothing saved\n", code: OwnerConfirmation.refusalExitCode)
        }
        // Admits again as it reads; the `managed:` init, so an invalid policy admits nothing.
        let value: FoundKeyValue
        switch SecretRelease(resolver: environment.resolver, managed: environment.managed)
            .readSource(source, named: field)
        {
        case .failure(let refusal): return refuse(readRefusal(refusal, field: field, store: store, source: source))
        case .success(let resolved): value = FoundKeyValue(bytes: Data(resolved.revealed()))
        }

        let recognised = KeyFingerprint.recognise(String(decoding: value.bytes, as: UTF8.self))
        let known = KnownSecretDefaults.gateway(for: name)
            ?? recognised.flatMap { KnownSecretDefaults.gateway(for: $0.provider.secretName) }
        guard let definition = flagDefinition ?? known.map(KeepPlan.definition) else {
            return refuse("✕ \(field) is new: pass --provider ID, or --gateway URL --base-url-env VAR · nothing saved\n")
        }
        if let recognised, let keyHost = KnownSecretDefaults.gateway(for: recognised.provider.secretName)
            .flatMap({ URL(string: $0.upstream)?.host }),
            case .gateway(let upstream, _, _, _, _, _) = definition, let host = URL(string: upstream)?.host,
            host != keyHost
        {
            return refuse("✕ \(store) holds \(recognised.phrase), but \(field) sends to \(host) · nothing saved\n")
        }
        // Checked live only at the host the definition sends to: never an
        // Azure or OpenRouter key to api.openai.com.
        var probe = recognised?.provider.probe ?? KeyFingerprint.provider(forSecretName: name)?.probe
        if let host = probe?.host.lowercased(), KeepCore.upstreamHost(definition)?.lowercased() != host { probe = nil }
        let check = probe.map { checker.check($0, value) }
        if case .rejected(let code)? = check, let check {
            if source.isHeldByPlatform { return refuse(noPlatformKey(field, host: probe?.host, code: code)) }
            return refuse(KeepScreen.rejected(recognised, check: check).replacingOccurrences(
                of: " · nothing kept" + KeepScreen.rejectedNext, with: " · nothing saved\n"))
        }

        var updated = current
        switch SecretsRun.newDefinition(
            name: name, from: definition, agents: [], description: description, source: source)
        {
        case .failure(let failure): return refuse("✕ \(failure.message) · nothing saved\n")
        case .success(let secret): updated.secrets.append(secret)
        }
        switch SecretsConfiguration.decode(updated.encoded()) {
        case .failure(let error): return refuse("✕ \(error.message) · nothing saved\n")
        case .success(let normalized): updated = normalized
        }
        if let reason = environment.managed.invalidReason {
            return refuse("✕ organization policy is invalid: \(reason) · nothing saved\n")
        }
        guard let secret = updated.secret(named: name) else { return refuse("✕ \(field) was not saved\n") }
        if let reason = SecretOrganizationRules.violation(secret, policy: environment.managed.policy) {
            return refuse("✕ organization policy: \(reason) · nothing saved\n")
        }
        if case .failure(let error) = updated.write(configDirectory: environment.configDirectory, by: .owner(approval)) {
            let failure = SecretsRun.failure(error)
            return KeepRun.Outcome(text: "✕ \(failure.message) · nothing saved\n", code: failure.exitCode)
        }
        return KeepRun.Outcome(text: saved(secret, store: store, check: check), code: 0)
    }

    /// The API refused the stand-in, so nothing put the key in on the way.
    static func noPlatformKey(_ field: String, host: String?, code: Int) -> String {
        "✕ \(host ?? "The provider") turned it down (\(code)): your platform added no \(field) to the request · nothing saved\n"
            + "> Set the key up at your platform for this host, then try again\n"
    }

    /// Why `--from` read nothing, or nothing usable. Every refusal saves nothing.
    /// The policy lines match the admission checks before the owner prompt.
    static func readRefusal(_ refusal: SecretRefusal, field: String, store: String, source: SecretSource) -> String {
        switch refusal {
        case .policyInvalid(let reason): return "✕ organization policy is invalid: \(reason) · nothing saved\n"
        case .refused(_, let reason):
            switch reason {
            case .organizationPolicy(let rule):
                return "✕ organization policy: \(rule.message(secret: field)) · nothing saved\n"
            case .resolution(let error) where source.isHeldByPlatform:
                return "✕ \(error.message) · nothing saved\n"
            case .resolution(let error):
                return "✕ \(store) could not read \(source.locator): \(error.message) · nothing saved\n"
            case .gatewayOnly, .expired, .unusableToken, .unusableCredentials, .unusableEnvironmentValue, .notText,
                .lineBreak:
                return "✕ \(store) could not read \(source.locator): the value could not be used · nothing saved\n"
            }
        }
    }

    /// The three lines of v6's frame:
    ///
    ///     ✓ STRIPE_KEY stays in 1Password · checked live (200)
    ///       sends to api.stripe.com · read-only
    ///     → rv run --secret STRIPE_KEY -- <command>
    static func saved(_ secret: SecretDefinition, store: String, check: KeyCheck?) -> String {
        let held = secret.source.isHeldByPlatform
        var text = "✓ \(DisplayedText.field(secret.name)) stays \(held ? "with" : "in") \(store) · "
            + "\(held ? platformCheckWords(check) : checkWords(check))\n"
        switch secret.delivery {
        case .gateway(let binding):
            text += "  sends to \(binding.upstream.host ?? binding.upstream.absoluteString) · "
                + "\(SecretsRun.allowText(binding.allow.map(\.text)))\n"
        case .awsSigV4(let binding):
            text += "  signs for \(binding.upstream.host ?? binding.upstream.absoluteString)\n"
        case .environment:
            text += "  goes into the command's environment, weaker than a stand-in\n"
        }
        return text + SecretsRun.nextStep(secret, inProfile: false)
    }

    /// rv read no key, so only a live call can say that the platform adds one.
    static func platformCheckWords(_ check: KeyCheck?) -> String {
        switch check {
        case .works(let code)?: "checked live (\(code))"
        case .limited(let code)?: "checked live (\(code), limited)"
        case .unsure(let code)?: "live check unclear (\(code))"
        case .offline?: "not checked live (offline)"
        case .rejected(let code)?: "rejected (\(code))"
        case nil: "not checked: rv knows no harmless call to try it with"
        }
    }

    static func checkWords(_ check: KeyCheck?) -> String {
        switch check {
        case .works(let code)?: "checked live (\(code))"
        case .limited(let code)?: "checked live (\(code), limited)"
        case .unsure(let code)?: "read it; live check unclear (\(code))"
        case .offline?: "read it; not checked live (offline)"
        case .rejected(let code)?: "rejected (\(code))"
        case nil: "read it"
        }
    }
}
