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
    static func words(_ place: BoxClaudeSignIn.Place = .here) -> ClaudeSignInWords {
        switch place {
        case .sharedFolder: .onceForEveryBox
        case .projectDisks: .oncePerProject
        }
    }

    /// Why `rv auth claude login` takes nothing.
    static var loginRefusal: String { words().loginRefusal }

    static func signIn(configDirectory: URL, place: BoxClaudeSignIn.Place = .here) -> BoxClaudeSignIn {
        BoxClaudeSignIn(
            stateRoot: configDirectory.appendingPathComponent("microvm", isDirectory: true).path, place: place)
    }

    /// The hint for a launch of `agent` on `project` in `wall`: only
    /// Claude, only in the Linux micro-VM (the one wall that keeps its
    /// login), and only while no login is known to be there.
    static func hint(
        agent: BoxAgentLogin?, wall: BoxWall, project: String, configDirectory: URL,
        place: BoxClaudeSignIn.Place = .here
    ) -> String? {
        guard wall == .linux, agent == .claude,
            signIn(configDirectory: configDirectory, place: place).isSignedIn(project: project) == false
        else { return nil }
        return words(place).hint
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

    /// `rv auth claude logout`: the login in every box and any token an
    /// earlier rv kept. One line for stdout.
    static func logout(
        environment: SecretsEnvironment, place: BoxClaudeSignIn.Place = .here,
        helper: String? = MicroVMHelper.locate(workspace: MicroVMHelper.noWorkspace)
    ) -> Result<String, CommandFailure> {
        forgetHeldToken(environment: environment).flatMap { forgot in
            let signIn = signIn(configDirectory: environment.configDirectory, place: place)
            var text: String
            switch signIn.signOut(ask: { signIn.askToRemove($0, helper: helper) }) {
            case .failure(let failure):
                return .failure(CommandFailure(
                    "could not remove Claude's login from \(DisplayedText.field(failure.path)): \(failure.reason)"))
            case .success(.exceptRunning(let boxes)):
                return .failure(CommandFailure(ClaudeSignInWords.stillRunning(boxes.count)))
            case .success(.everywhere): text = words(place).signedOut + "\n"
            case .success(.nothingThere): text = ClaudeSignInWords.nothingThere + "\n"
            }
            if forgot { text += "Removed the Claude token an earlier rv kept.\n" }
            return .success(text)
        }
    }
}
