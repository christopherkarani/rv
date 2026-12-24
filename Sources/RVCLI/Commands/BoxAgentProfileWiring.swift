import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVPolicy
import RVSecrets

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
    /// No profile serves the agent here, and one rv made for another
    /// folder stages exactly these secrets: this folder joins it, so
    /// folders share a profile instead of filling the store's 32.
    case join(profileID: String, project: String)
    /// This folder shares an rv-made profile whose secrets would change for
    /// it: it leaves that profile (the other folders keep theirs), then
    /// joins or creates one of its own.
    indirect case leave(profileID: String, project: String, then: BoxAgentProfileWiring)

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
        case .opencode?:
            names.formUnion(OpenCodeProviderKey.secretNames)
            names.insert(CodexChatGPTLogin.secretName)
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
            guard profile.projects.count > 1, profile.projects.contains(project) else { return .replace(updated) }
            return .leave(
                profileID: profile.id, project: project,
                then: placement(agent: word, project: project, secrets: updated.secrets, policy: policy, leaving: profile.id))
        case .success(let profile?):
            let missing = fitting(held, into: profile).filter { profile.secrets.contains($0) == false }
            let room = Array(missing.prefix(max(0, maximumSecrets - profile.secrets.count)))
            return room.isEmpty ? .none : .attach(profileID: profile.id, secrets: room)
        case .success(nil):
            guard held.isEmpty == false else { return .none }
            return placement(agent: word, project: project, secrets: Array(held.prefix(maximumSecrets)), policy: policy)
        }
    }

    /// Where a folder with no profile goes: into an rv-made profile for the
    /// same agent that stages the same secrets and has room, else a new one.
    static func placement(
        agent word: String, project: String, secrets: [String], policy: RuntimeResourcePolicy, leaving: String? = nil
    ) -> BoxAgentProfileWiring {
        var marks = [word]
        let program = BoxAgentFrontDoor.executableName(word)
        if marks.contains(program) == false { marks.append(program) }
        if let shared = policy.profiles.first(where: { profile in
            profile.id != leaving && isBare(profile) && Set(profile.agents) == Set(marks) && Set(profile.secrets) == Set(secrets)
                && profile.projects.count < maximumProjects
        }) {
            return .join(profileID: shared.id, project: project)
        }
        return .create(RuntimeResourceProfile(
            id: BoxPlan.freeProfileID("box-\(program)", policy: policy), projects: [project], agents: marks,
            secrets: secrets, managedBy: RuntimeResourceProfile.managedByRV))
    }

    /// The store's caps (`RuntimeResourcePolicyStore`): profiles in the
    /// file, folders in one profile.
    static let maximumProfiles = 32
    static let maximumProjects = 32

    /// An rv-made profile that holds only folders, agent marks and secrets
    /// (what the front door writes), so folders can share it.
    static func isBare(_ profile: RuntimeResourceProfile) -> Bool {
        madeByRV(profile)
            && profile == RuntimeResourceProfile(
                id: profile.id, projects: profile.projects, agents: profile.agents, secrets: profile.secrets,
                managedBy: profile.managedBy)
    }

    /// `policy` with room made the only safe way: rv-made profiles forget
    /// folders that are gone (one left with none goes), and bare ones for
    /// the same agent and secrets merge into the first of them. Profiles
    /// the user wrote are never touched.
    static func compacted(_ policy: RuntimeResourcePolicy, exists: (String) -> Bool) -> RuntimeResourcePolicy {
        var profiles: [RuntimeResourceProfile] = []
        for var profile in policy.profiles {
            if profile.id == policy.defaultProfile {
                profiles.append(profile)
                continue
            }
            if madeByRV(profile) {
                profile.projects = profile.projects.filter(exists)
                if profile.projects.isEmpty { continue }
            }
            if isBare(profile),
                let index = profiles.firstIndex(where: { kept in
                    kept.id != policy.defaultProfile && isBare(kept) && Set(kept.agents) == Set(profile.agents) && Set(kept.secrets) == Set(profile.secrets)
                        && kept.projects.count < maximumProjects
                })
            {
                let room = maximumProjects - profiles[index].projects.count
                let moving = profile.projects.filter { profiles[index].projects.contains($0) == false }
                profiles[index].projects += moving.prefix(room)
                profile.projects = Array(moving.dropFirst(room))
                if profile.projects.isEmpty { continue }
            }
            profiles.append(profile)
        }
        var updated = policy
        updated.profiles = profiles
        return updated
    }

    static let tooManyProfiles =
        "too many box profiles in runtime-resources.json (\(maximumProfiles) is the limit, and rv could not free one)"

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
            "Profile \(DisplayedText.field(id)) now stages \(secrets.joined(separator: ", ")) as placeholders"
        case .replace(let profile):
            profile.secrets.isEmpty
                ? "Profile \(DisplayedText.field(profile.id)) stages nothing now"
                : "Profile \(DisplayedText.field(profile.id)) now stages \(profile.secrets.joined(separator: ", ")) as placeholders"
        case .create(let profile):
            "Added profile \(DisplayedText.field(profile.id)) for this project: \(profile.secrets.joined(separator: ", ")) as placeholders"
        case .join(let id, _):
            "Profile \(DisplayedText.field(id)) now serves this project too"
        case .leave(_, _, let then):
            then.line
        }
    }

    /// Writes the change to runtime-resources.json. `exists`: whether a
    /// folder is still there (room is made only when the file is full).
    func apply(
        configDirectory: URL, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Result<Void, CommandFailure> {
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
            return Self.update(configDirectory) { policy in
                var updated = policy
                if updated.profiles.count >= Self.maximumProfiles { updated = Self.compacted(updated, exists: exists) }
                guard updated.profiles.count < Self.maximumProfiles else { return .failure(CommandFailure(Self.tooManyProfiles)) }
                var added = profile
                if updated.profiles.contains(where: { $0.id == profile.id }) {
                    added.id = BoxPlan.freeProfileID(profile.id, policy: updated)
                }
                updated.profiles.append(added)
                return .success(updated)
            }
        case .join(let id, let project):
            return Self.update(configDirectory) { policy in
                var updated = policy
                guard let index = updated.profiles.firstIndex(where: { $0.id == id }),
                    updated.profiles[index].projects.count < Self.maximumProjects
                else { return .failure(CommandFailure("profile \(DisplayedText.field(id)) changed while rv was adding this folder; run it again")) }
                if updated.profiles[index].projects.contains(project) == false { updated.profiles[index].projects.append(project) }
                return .success(updated)
            }
        case .leave(let id, let project, let then):
            let left = Self.update(configDirectory) { policy in
                var updated = policy
                if let index = updated.profiles.firstIndex(where: { $0.id == id }) {
                    updated.profiles[index].projects.removeAll { $0 == project }
                    if updated.profiles[index].projects.isEmpty { updated.profiles.remove(at: index) }
                }
                return .success(updated)
            }
            if case .failure = left { return left }
            return then.apply(configDirectory: configDirectory, exists: exists)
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

extension BoxAgentProfileWiring {
    /// Loads runtime-resources.json, changes it, and writes it back.
    static func update(
        _ configDirectory: URL, _ change: (RuntimeResourcePolicy) -> Result<RuntimeResourcePolicy, CommandFailure>
    ) -> Result<Void, CommandFailure> {
        let policy: RuntimeResourcePolicy
        switch RuntimeResourcePolicyStore.load(from: configDirectory) {
        case .failure(let error): return .failure(CommandFailure(RuntimeResourcePolicyFile.message(error)))
        case .success(let loaded): policy = loaded
        }
        switch change(policy) {
        case .failure(let failure): return .failure(failure)
        case .success(let updated):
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
        if case .failure(let error) = updated.write(configDirectory: environment.configDirectory, by: .unasked(.boxGitAccess)) {
            return .failure(SecretsRun.failure(error))
        }
        return .success(updated)
    }
}
