import Foundation
import RVPolicy
import RVSecrets

/// Which of the keys rv keeps an agent's box starts with (Chris, 21 Dec
/// 2026: every box starts with your keys). In a project that lists its keys
/// (`.env.schema`), the ones it lists; the list can only narrow. Elsewhere,
/// every key rv keeps in its own store. Always as stand-ins.
package enum BoxProjectKeys {
    package struct Choice: Equatable, Sendable {
        package var names: [String] = []
        /// Listed here and not kept, in the list's order.
        package var missing: [String] = []
        /// The names the project lists; nil when it has no list.
        package var listed: Set<String>?
    }

    /// Names a box never gets as a variable for `agent`: what the agent
    /// signs in with would replace its sign-in, and git and gh have a way
    /// of their own (`BoxGitAccess`, `BoxGitHubAPI`).
    static func reserved(_ agent: BoxAgentLogin) -> Set<String> {
        var names: Set<String> = [
            BoxGitAccess.secretName, BoxGitHubAPI.secretName, "GITHUB_TOKEN", "GH_TOKEN",
            BoxAgentLogin.claude.recipe.secretName, CodexChatGPTLogin.secretName,
        ]
        switch agent {
        case .claude: names.formUnion(["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"])
        case .codex: names.formUnion(["OPENAI_API_KEY", "CODEX_API_KEY"])
        case .agy: names.formUnion(["GEMINI_API_KEY", "GOOGLE_API_KEY"])
        case .opencode: names.formUnion(OpenCodeProviderKey.secretNames)
        case .pi: names.formUnion(PiProviders.variables)
        }
        return names
    }

    /// `taken`: variables the launch already sets.
    package static func choose(
        project: URL, home: URL, configuration: SecretsConfiguration, agent: BoxAgentLogin, taken: Set<String> = []
    ) -> Choice {
        var choice = Choice()
        let reserved = reserved(agent)
        var wanted: [SecretDefinition]
        if case .found(let list) = ProjectKeys.find(from: project, home: home), list.keys.isEmpty == false {
            choice.listed = Set(list.keys.map(\.name))
            choice.missing = list.missing(Set(configuration.secrets.map(\.name))).map(\.name).filter { reserved.contains($0) == false }
            wanted = list.keys.compactMap { configuration.secret(named: $0.name) }
        } else {
            // Another vault may ask for its own unlock: only when listed.
            wanted = configuration.secrets.filter { if case .keychain = $0.source { true } else { false } }
        }
        wanted.removeAll { canStandIn($0, agent: agent) == false || KeyPair.isLive($0.name) }
        var used = taken
        for definition in wanted {
            let variables = definition.stagedVariables
            // Two keys for one address: the first keeps it.
            guard variables.contains(where: used.contains) == false else { continue }
            used.formUnion(variables)
            choice.names.append(definition.name)
        }
        return choice
    }

    /// Whether `agent` may hold a stand-in for this key at all.
    static func canStandIn(_ definition: SecretDefinition, agent: BoxAgentLogin) -> Bool {
        guard case .gateway = definition.delivery, reserved(agent).contains(definition.name) == false else { return false }
        return definition.stages(forAgent: agent.rawValue)
    }
}

extension BoxCopySecretMask.Manifest {
    /// Every variable the project's own files speak for: its keys, and where
    /// their calls go.
    var variables: Set<String> {
        Set(swaps.flatMap { swap in [swap.name] + (swap.gateway.map { [$0.baseURLEnv] + $0.alsoBaseURLEnvs } ?? []) })
    }
}

extension SecretLaunchBroker {
    /// The project's keys for a box launch. One that can't be read now (a
    /// locked vault, an expired key) is left out, never the box's end.
    func leaseProjectKeys(
        project: String, home: String, agent: BoxAgentLogin, taken: Set<String>, gatewayPort: Int? = nil
    ) -> (lease: SecretLease, choice: BoxProjectKeys.Choice) {
        guard case .success(let configuration) = SecretsConfiguration.load(configDirectory: keyDirectory) else {
            return (.empty, BoxProjectKeys.Choice())
        }
        var choice = BoxProjectKeys.choose(
            project: URL(fileURLWithPath: project, isDirectory: true), home: URL(fileURLWithPath: home, isDirectory: true),
            configuration: configuration, agent: agent, taken: taken)
        if case .success(let all) = lease(
            names: choice.names, agent: agent.rawValue, gatewayPort: gatewayPort, project: project)
        {
            return (all, choice)
        }
        var lease = SecretLease.empty
        choice.names = choice.names.filter { name in
            guard case .success(let one) = self.lease(
                names: [name], agent: agent.rawValue, gatewayPort: gatewayPort, project: project)
            else { return false }
            lease = lease.merging(one)
            return true
        }
        return (lease, choice)
    }
}
