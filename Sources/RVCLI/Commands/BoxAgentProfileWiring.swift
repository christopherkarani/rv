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
    /// A profile rv made keeps what rv holds now: a login that was logged
    /// out (or git for a project with no GitHub remote) leaves it, so the
    /// lease never names a gone secret. Anything else in it stays.
    case replace(RuntimeResourceProfile)

    /// The secrets a box launch of `agent` should lease, of those rv holds
    /// with gateway delivery: its login, then git when the project has a
    /// GitHub remote.
    static func heldSecrets(
        login: BoxAgentHeldLogin?, remote: GitHubRemote?, configuration: SecretsConfiguration, also: [String] = []
    ) -> [String] {
        let leased = BoxAgentLaunchPlan.leaseNames(login: login, remote: remote, configuration: configuration)
        return (also.filter { leased.contains($0) == false } + leased).filter { name in
            if case .gateway = configuration.secret(named: name)?.delivery { return true }
            return false
        }
    }

    /// The secret names rv itself puts in a box profile for `word`: the
    /// agent's possible logins, the git secret and gh's key. Only these are ever
    /// taken out of a profile rv made; a secret the user added stays.
    static func managedSecrets(agent word: String) -> Set<String> {
        var names: Set<String> = [BoxGitAccess.secretName, BoxGitHubAPI.secretName]
        switch BoxAgentLogin(agentName: word) {
        // Claude signs in inside the box; the token an earlier rv kept is
        // still taken out of a profile rv made, so no lease names it.
        case .claude?: names.insert(BoxAgentLogin.claude.recipe.secretName)
        case .codex?:
            names.insert(CodexChatGPTLogin.secretName)
            names.insert(BoxAgentHeldLogin.codexAPIKey.secretName)
        case .agy?: names.insert(BoxAgentHeldLogin.geminiAPIKey.secretName)
        case .opencode?: names.formUnion(OpenCodeProviderKey.secretNames)
        // Every key Pi can use: one gone from rv's store leaves the profile.
        case .pi?: names.formUnion(PiProviders.variables)
        case nil: break
        }
        return names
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
            let managed = managedSecrets(agent: word)
            let held = fitting(held, into: profile)
            let kept = profile.secrets.filter { managed.contains($0) == false || held.contains($0) }
            let added = Array(held.filter { kept.contains($0) == false }.prefix(max(0, maximumSecrets - kept.count)))
            guard kept != profile.secrets || added.isEmpty == false else { return .none }
            var updated = profile
            updated.secrets = kept + added
            return .replace(updated)
        case .success(let profile?):
            let missing = fitting(held, into: profile).filter { profile.secrets.contains($0) == false }
            let room = Array(missing.prefix(max(0, maximumSecrets - profile.secrets.count)))
            return room.isEmpty ? .none : .attach(profileID: profile.id, secrets: room)
        case .success(nil):
            guard held.isEmpty == false else { return .none }
            var marks = [word]
            let program = BoxAgentFrontDoor.executableName(word)
            if marks.contains(program) == false { marks.append(program) }
            return .create(RuntimeResourceProfile(
                id: BoxPlan.freeProfileID("box-\(program)", policy: policy), projects: [project], agents: marks,
                secrets: Array(held.prefix(maximumSecrets)), managedBy: RuntimeResourceProfile.managedByRV))
        }
    }

    /// A profile stages at most this many secrets (`RuntimeResourcePolicyStore`).
    static let maximumSecrets = 16

    /// `held` without the names the profile already sets another way (an
    /// `environment` or `keychain` variable): the store refuses a profile
    /// that names one variable twice, and the box then started with no
    /// login at all ("runtime-resources.json is invalid", rv opencode,
    /// 19 Dec 2026). The profile's own setting stays.
    static func fitting(_ held: [String], into profile: RuntimeResourceProfile) -> [String] {
        let taken = Set(profile.environment.map(\.name) + profile.keychain.map(\.env))
        return held.filter { taken.contains($0) == false }
    }

    /// A profile the front door wrote, as its own mark says (not its name:
    /// a `box-` profile the user wrote is theirs). Only these lose a
    /// secret; the user's own are only ever added to.
    static func madeByRV(_ profile: RuntimeResourceProfile) -> Bool {
        profile.managedBy == RuntimeResourceProfile.managedByRV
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
    /// no GitHub login in its key store. An earlier rv's clone-only
    /// definition counts as missing: it is replaced so push works (the
    /// edge rules decide each push).
    static func missing(_ configuration: SecretsConfiguration) -> SecretDefinition? {
        guard let login = configuration.secret(named: "GITHUB_TOKEN") else { return nil }
        if let stored = configuration.secret(named: BoxGitAccess.secretName) {
            guard BoxGitAccess.isEarlierDefinition(stored, sharing: login) else { return nil }
        }
        return BoxGitAccess.definition(sharing: login)
    }

    /// gh's key for boxes (`RV_GH_GITHUB`), or nil when it is there
    /// already (as rv or the user wrote it) or rv holds no GitHub login in
    /// its key store.
    static func missingGitHubAPI(_ configuration: SecretsConfiguration) -> SecretDefinition? {
        guard let login = configuration.secret(named: "GITHUB_TOKEN"),
            configuration.secret(named: BoxGitHubAPI.secretName) == nil
        else { return nil }
        return BoxGitHubAPI.definition(sharing: login)
    }

    /// Adds the git and gh definitions when they are missing, or replaces
    /// the earlier clone-only git one. Nothing is read from the key store:
    /// the definitions only name the login's item.
    static func ensure(environment: SecretsEnvironment) -> Result<SecretsConfiguration, CommandFailure> {
        let current: SecretsConfiguration
        switch SecretsRun.configuration(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): current = loaded
        }
        let definitions = [missing(current), missingGitHubAPI(current)].compactMap { $0 }
        guard definitions.isEmpty == false else { return .success(current) }
        if let reason = environment.managed.invalidReason {
            return .failure(CommandFailure("organization policy is invalid: \(reason)"))
        }
        for definition in definitions {
            if let reason = SecretOrganizationRules.violation(definition, policy: environment.managed.policy) {
                return .failure(CommandFailure("organization policy: \(reason)"))
            }
        }
        var updated = current
        for definition in definitions {
            if let index = updated.secrets.firstIndex(where: { $0.name == definition.name }) {
                var replaced = definition
                replaced.description = updated.secrets[index].description ?? definition.description
                replaced.expires = updated.secrets[index].expires
                updated.secrets[index] = replaced
            } else {
                updated.secrets.append(definition)
            }
        }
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
