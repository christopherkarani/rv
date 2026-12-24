#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVIsolation
import RVPolicy
import RVSecrets

/// The first `rv box <agent>` signs the agent in, in place (piece 3.1):
/// no separate command to learn. Runs only at a terminal and only while rv
/// holds no login for that agent; a script or a refused sign-in launches
/// as before. Claude is never offered: it signs itself in inside the box.
enum LoginFirstRun {
    /// The login to offer before this launch, or nil: none while rv holds
    /// any login for the agent (Codex: its ChatGPT sign-in or an API key).
    /// A ChatGPT sign-in ChatGPT refused (`codexSignInRefused`) is no
    /// login: Codex is offered the sign-in again, in place.
    static func offer(
        agentName: String?, executable: String, configuration: SecretsConfiguration, atTerminal: Bool,
        codexAccount: CodexChatGPTLogin.Account? = nil, codexSignInRefused: Bool = false
    ) -> BoxAgentLogin? {
        guard atTerminal else { return nil }
        let name = agentName ?? (executable as NSString).lastPathComponent
        guard let agent = BoxAgentLogin(agentName: name), agent.recipe.holdsLogin else { return nil }
        let codexSignIn = agent == .codex && codexSignInRefused == false
            && configuration.secret(named: CodexChatGPTLogin.secretName) != nil
        let account = codexSignInRefused ? nil : codexAccount
        let held = BoxAgentHeldLogin.held(agent, configuration: configuration, codexAccount: account) != nil
        return held || codexSignIn ? nil : agent
    }

    /// Signs in and stores the login, wired into the launch's profile when
    /// it has one. Lines for stderr; never fails the launch. True when a
    /// login was stored just now (the first start's extra words follow).
    @discardableResult
    static func run(
        agentName: String?, executable: String, profileID: String?, home: HomeDirectory, say: (String) -> Void
    ) -> Bool {
        if BoxAgentLogin(agentName: agentName ?? (executable as NSString).lastPathComponent) == .pi {
            // Many keys, one question at most (`LoginPiSignIn`).
            return LoginPiSignIn.run(home: home, forced: false, say: say)
        }
        let environment = SecretsEnvironment.live(home: home)
        guard case .success(let configuration) = SecretsRun.configuration(environment) else { return false }
        let refused = LoginCodexChatGPT.refused(configuration: configuration, environment: environment)
        guard let agent = offer(
            agentName: agentName, executable: executable, configuration: configuration,
            atTerminal: isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1, codexSignInRefused: refused),
            agent == .opencode || LoginProvider.agentLogin(agent) != nil
        else { return false }
        let palette = BoxInk.palette(isTerminal: isatty(STDERR_FILENO) == 1, environment: CLIProcess.environment())
        let clock = ContinuousClock()
        let began = clock.now
        func seconds() -> Double {
            let elapsed = began.duration(to: clock.now).components
            return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        }
        let shownName = switch agent {
        case .claude: "Claude"
        case .codex: "Codex"
        case .agy: "Antigravity"
        case .opencode: "OpenCode"
        case .pi: "Pi"
        }
        if agent == .codex {
            if refused { say("\(CommandVocabulary.Glyph.watched.rawValue) \(LoginCodexChatGPT.refusedWords); sign in once more\n") }
            // Codex signs in with ChatGPT; an API key stays one command away.
            // rv ink: a spinner while the browser sign-in waits, then one ✓.
            switch LoginCodexChatGPT.connect(
                environment: environment, deviceCode: false, atTerminal: true, intro: false, say: say)
            {
            case .failure(let failure):
                say(BoxFrontDoorLines.notSignedInLines(
                    "Codex", why: failure.message, later: "rv auth codex login (or --api-key)", palette: palette))
                return false
            case .success:
                say(BoxFrontDoorLines.signedInLine("ChatGPT", seconds: seconds(), palette: palette))
                if let profileID, case .failure(let failure) = InitRun.attachSecret(
                    CodexChatGPTLogin.secretName, profileID: profileID, configDirectory: environment.configDirectory)
                {
                    say("\(CommandVocabulary.Glyph.watched.rawValue) Stored, but not added to profile \(DisplayedText.field(profileID)): \(failure.message)\n")
                }
            }
            return true
        }
        // OpenCode takes an OpenAI or Anthropic key; its prefix says which.
        var stored: String?
        let acquired = LoginAgentSignIn.acquire(
            agent.recipe, readStdin: false, atTerminal: true, variables: ProcessInfo.processInfo.environment,
            prompt: { SecretsRun.readValue(name: agent.recipe.displayName, stdinIsTTY: true, label: "  › ") }, say: say)
        switch acquired.flatMap({ found -> Result<String, CommandFailure> in
            let provider = agent == .opencode ? LoginProvider.openCodeKey(found.value) : LoginProvider.agentLogin(agent)
            guard let provider else { return .failure(CommandFailure("rv's provider catalog did not load; nothing was stored")) }
            stored = provider.secretName
            return LoginRun.connect(provider: provider.id, value: found.value, origin: found.origin, environment: environment)
        }) {
        case .failure(let failure):
            say(BoxFrontDoorLines.notSignedInLines(
                shownName, why: failure.message, later: "rv auth \(agent.rawValue) login", palette: palette))
            return false
        case .success:
            say(BoxFrontDoorLines.signedInLine(shownName, seconds: seconds(), palette: palette))
            if let profileID, let stored, case .failure(let failure) = InitRun.attachSecret(
                stored, profileID: profileID, configDirectory: environment.configDirectory)
            {
                say("\(CommandVocabulary.Glyph.watched.rawValue) Stored, but not added to profile \(DisplayedText.field(profileID)): \(failure.message)\n")
            }
            return true
        }
    }
}
