import Foundation
import RVDomain
import RVIsolation
import RVPolicy

/// How `rv claude`, `rv codex` and `rv agy` get the logins rv holds into
/// the box (6.1 with 3.4 to 3.6). A box leases only what the project's
/// resource profile names, so the front door makes sure that profile
/// names the agent's login and, when the project has a GitHub remote, the
/// git secret (the lease pins it to that one repository). Pure; `apply`
/// writes the result.
///
/// Only gateway-delivered secrets are wired: in the box they are
/// placeholders the gateway swaps, so the canary property holds and a VM
/// can take the profile (it grants no host paths).
enum BoxAgentProfileWiring: Equatable {
    /// Nothing to change: no login held, or the profile already names it.
    case none
    /// Add these secrets to the profile that serves the agent here.
    case attach(profileID: String, secrets: [String])
    /// No profile serves the agent here: add this placeholder-only one.
    case create(RuntimeResourceProfile)
    /// A profile rv made stages exactly what rv holds now: a login that
    /// was logged out leaves it, so the lease never names a gone secret.
    case replace(RuntimeResourceProfile)

    /// The secrets a box launch of `agent` should lease, of those rv holds
    /// with gateway delivery: its login, then git when the project has a
    /// GitHub remote.
    static func heldSecrets(
        login: BoxAgentHeldLogin?, remote: GitHubRemote?, configuration: SecretsConfiguration
    ) -> [String] {
        BoxAgentLaunchPlan.leaseNames(login: login, remote: remote, configuration: configuration).filter { name in
            if case .gateway = configuration.secret(named: name)?.delivery { return true }
            return false
        }
    }

    /// What to change so the profile `rv box <word>` resolves here names
    /// `held`. A refusal from the profile choice (two profiles claim the
    /// agent, say) changes nothing: `rv box` says it next.
    static func plan(
        agent word: String, wall: BoxWall, project: String, policy: RuntimeResourcePolicy, held: [String]
    ) -> BoxAgentProfileWiring {
        let chosen = BoxPlan.profile(
            for: .agent(word, arguments: []), named: nil, wall: wall, policy: policy, project: project,
            workingDirectory: project)
        switch chosen {
        case .failure:
            return .none
        case .success(let profile?) where madeByRV(profile):
            guard profile.secrets != held else { return .none }
            var updated = profile
            updated.secrets = held
            return .replace(updated)
        case .success(let profile?):
            let missing = held.filter { profile.secrets.contains($0) == false }
            return missing.isEmpty ? .none : .attach(profileID: profile.id, secrets: missing)
        case .success(nil):
            guard held.isEmpty == false else { return .none }
            var marks = [word]
            let program = BoxAgentFrontDoor.executableName(word)
            if marks.contains(program) == false { marks.append(program) }
            return .create(RuntimeResourceProfile(
                id: BoxPlan.freeProfileID("box-\(program)", policy: policy), projects: [project], agents: marks,
                secrets: held))
        }
    }

    /// A profile the front door wrote: a `box-` id, marks and secrets,
    /// nothing else. Only these are rewritten; the user's own are only
    /// ever added to.
    static func madeByRV(_ profile: RuntimeResourceProfile) -> Bool {
        profile.id.hasPrefix("box-") && profile.agents.isEmpty == false
            && RuntimeResourceProfile(
                id: profile.id, projects: profile.projects, agents: profile.agents, secrets: profile.secrets) == profile
    }

    /// The line that tells the user what changed, or nil.
    var line: String? {
        switch self {
        case .none: nil
        case .attach(let id, let secrets):
            "rv: profile \(DisplayedText.field(id)) now stages \(secrets.joined(separator: ", ")) as placeholders"
        case .replace(let profile):
            profile.secrets.isEmpty
                ? "rv: profile \(DisplayedText.field(profile.id)) stages nothing now"
                : "rv: profile \(DisplayedText.field(profile.id)) now stages \(profile.secrets.joined(separator: ", ")) as placeholders"
        case .create(let profile):
            "rv: added profile \(DisplayedText.field(profile.id)) for this project: \(profile.secrets.joined(separator: ", ")) as placeholders"
        }
    }

    /// Writes the change to runtime-resources.json.
    func apply(configDirectory: URL) -> Result<Void, CommandFailure> {
        switch self {
        case .none:
            return .success(())
        case .attach(let id, let secrets):
            for secret in secrets {
                if case .failure(let failure) = InitRun.attachSecret(secret, profileID: id, configDirectory: configDirectory) {
                    return .failure(failure)
                }
            }
            return .success(())
        case .create(let profile):
            return InitRun.writeProfile(profile, configDirectory: configDirectory)
        case .replace(let profile):
            let policy: RuntimeResourcePolicy
            switch RuntimeResourcePolicyStore.load(from: configDirectory) {
            case .failure(let error): return .failure(CommandFailure(RuntimeResourcePolicyFile.message(error)))
            case .success(let loaded): policy = loaded
            }
            guard let index = policy.profiles.firstIndex(where: { $0.id == profile.id }) else { return .success(()) }
            var updated = policy
            updated.profiles[index] = profile
            return RuntimeResourcePolicyFile.write(updated, configDirectory: configDirectory)
                .map { _ in () }.mapError { CommandFailure(RuntimeResourcePolicyFile.message($0)) }
        }
    }
}

/// The git secret boxes lease (`RV_GIT_GITHUB`), defined once from the
/// GitHub login rv holds. Pure `missing`; `ensure` writes secrets.json.
enum BoxGitSecret {
    /// The definition to add, or nil when it is there already or rv holds
    /// no GitHub login in its key store.
    static func missing(_ configuration: SecretsConfiguration) -> SecretDefinition? {
        guard configuration.secret(named: BoxGitAccess.secretName) == nil,
            let login = configuration.secret(named: "GITHUB_TOKEN")
        else { return nil }
        return BoxGitAccess.definition(sharing: login)
    }

    /// Adds the definition when it is missing. Nothing is read from the
    /// key store: the definition only names the login's item.
    static func ensure(environment: SecretsEnvironment) -> Result<SecretsConfiguration, CommandFailure> {
        let current: SecretsConfiguration
        switch SecretsRun.configuration(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): current = loaded
        }
        guard let definition = missing(current) else { return .success(current) }
        if let reason = environment.managed.invalidReason {
            return .failure(CommandFailure("organization policy is invalid: \(reason)"))
        }
        if let reason = SecretOrganizationRules.violation(definition, policy: environment.managed.policy) {
            return .failure(CommandFailure("organization policy: \(reason)"))
        }
        var updated = current
        updated.secrets.append(definition)
        switch SecretsConfiguration.decode(updated.encoded()) {
        case .failure(let error): return .failure(CommandFailure(error.message))
        case .success(let normalized): updated = normalized
        }
        if case .failure(let error) = updated.write(configDirectory: environment.configDirectory) {
            return .failure(SecretsRun.failure(error))
        }
        return .success(updated)
    }
}
