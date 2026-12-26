import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVPresentation
import RVSecrets

/// Claude's own login in boxes, as rv's commands speak of it. Claude signs
/// itself in inside the box and keeps its login file there; what rv may do
/// about it is `BoxClaudeSignIn`, which never opens it. This also removes
/// the setup-token an earlier rv kept, which rv no longer holds or leases.
enum BoxClaudeLoginHost {
    static func signIn(configDirectory: URL) -> BoxClaudeSignIn {
        BoxClaudeSignIn(stateRoot: configDirectory.appendingPathComponent("microvm", isDirectory: true).path)
    }

    /// The hint for a launch of `agent` in `wall`: only Claude, only in the
    /// walls that share the login's folder (the Linux micro-VM and the
    /// lighter box), and only while no login is there.
    static func hint(agent: BoxAgentLogin?, wall: BoxWall, configDirectory: URL) -> String? {
        guard wall == .linux || wall == .lighter, agent == .claude, signIn(configDirectory: configDirectory).isSignedIn == false
        else { return nil }
        return ClaudeSignInWords.hint
    }

    /// Whether `definition` is the setup-token an earlier rv kept for
    /// Claude boxes (`rv auth claude login` wrote it with this description).
    static func isHeldToken(_ definition: SecretDefinition) -> Bool {
        definition.name == BoxAgentLogin.claude.recipe.secretName
            && (definition.description ?? "").hasPrefix("Claude Code (subscription) login")
    }

    /// Removes the setup-token an earlier rv kept, definition and Keychain
    /// value. True when there was one. A secret of the same name the user
    /// defined themselves is left alone.
    static func forgetHeldToken(environment: SecretsEnvironment) -> Result<Bool, CommandFailure> {
        guard case .success(let configuration) = SecretsRun.configuration(environment),
            let definition = configuration.secret(named: BoxAgentLogin.claude.recipe.secretName), isHeldToken(definition)
        else { return .success(false) }
        return SecretsRun.remove(
            name: definition.name, environment: environment, by: .tightening("sign-in removed")
        ).map { _ in true }
    }

    /// `rv auth claude logout`: the login every box shares and any token an
    /// earlier rv kept. One line for stdout.
    static func logout(environment: SecretsEnvironment) -> Result<String, CommandFailure> {
        forgetHeldToken(environment: environment).flatMap { forgot in
            do throws(BoxClaudeSignIn.Failure) {
                let signedOut = try signIn(configDirectory: environment.configDirectory).signOut()
                return .success((signedOut ? ClaudeSignInWords.signedOut : ClaudeSignInWords.nothingThere) + "\n"
                    + (forgot ? "Removed the Claude token an earlier rv kept.\n" : ""))
            } catch {
                return .failure(CommandFailure(
                    "could not remove Claude's login from \(DisplayedText.field(error.path)): \(error.reason)"))
            }
        }
    }
}
