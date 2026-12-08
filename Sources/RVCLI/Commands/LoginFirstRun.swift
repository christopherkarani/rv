#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVIsolation
import RVPolicy

/// The first `rv box <agent>` signs the agent in, in place (piece 3.1):
/// no separate command to learn. Runs only at a terminal and only while rv
/// holds no login for that agent; a script or a refused sign-in launches
/// as before.
enum LoginFirstRun {
    /// The login to offer before this launch, or nil.
    static func offer(
        agentName: String?, executable: String, configuration: SecretsConfiguration, atTerminal: Bool
    ) -> BoxAgentLogin? {
        guard atTerminal else { return nil }
        let name = agentName ?? (executable as NSString).lastPathComponent
        guard let agent = BoxAgentLogin(agentName: name) else { return nil }
        return configuration.secret(named: agent.recipe.secretName) == nil ? agent : nil
    }

    /// Signs in and stores the login, wired into the launch's profile when
    /// it has one. Lines for stderr; never fails the launch.
    static func run(
        agentName: String?, executable: String, profileID: String?, home: HomeDirectory, say: (String) -> Void
    ) {
        let environment = SecretsEnvironment.live(home: home)
        guard case .success(let configuration) = SecretsRun.configuration(environment),
            let agent = offer(
                agentName: agentName, executable: executable, configuration: configuration,
                atTerminal: isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1),
            let provider = LoginProvider.agentLogin(agent)
        else { return }
        let acquired = LoginAgentSignIn.acquire(
            agent.recipe, readStdin: false, atTerminal: true, variables: ProcessInfo.processInfo.environment,
            prompt: { SecretsRun.readValue(name: provider.secretName, stdinIsTTY: true) }, say: say)
        switch acquired.flatMap({ found in
            LoginRun.connect(provider: provider.id, value: found.value, origin: found.origin, environment: environment)
        }) {
        case .failure(let failure):
            say("rv: \(failure.message); the box starts without it. Later: rv login connect \(agent.rawValue)\n")
        case .success:
            say("rv: signed in to \(agent.recipe.displayName) for your boxes.\n")
            if let profileID, case .failure(let failure) = InitRun.attachSecret(
                provider.secretName, profileID: profileID, configDirectory: environment.configDirectory)
            {
                say("rv: stored, but not added to profile \(DisplayedText.field(profileID)): \(failure.message)\n")
            }
        }
    }
}
