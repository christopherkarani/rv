#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVSecrets

/// The Mac side of Claude's own login in boxes (`BoxClaudeLogin`). Claude
/// signs itself in inside the box and keeps its login file in one folder
/// every box shares. rv only checks that the file exists (to say "Claude
/// will ask you to sign in") and deletes it on sign-out; it never opens it.
/// It also removes the setup-token an earlier rv kept, which rv no longer
/// holds or leases.
enum BoxClaudeLoginHost {
    /// Why `rv auth claude login` takes nothing.
    static let connectRefusal =
        "Claude signs in inside the box: run rv claude and sign in when Claude asks, once for every box on this Mac. "
        + "rv never holds Claude logins"

    /// The `→` line under the ready line when Claude will ask to sign in.
    static let signInHint = "Claude will ask you to sign in, once. Every box on this Mac shares it."

    /// The shared login folder: `<config>/microvm/claude-login`.
    static func folder(configDirectory: URL) -> String {
        BoxClaudeLogin.hostFolder(
            stateRoot: configDirectory.appendingPathComponent("microvm", isDirectory: true).path)
    }

    /// Whether Claude left a login file there: a regular file, by `lstat`
    /// alone. Its contents are Claude's.
    static func hasLogin(configDirectory: URL) -> Bool {
        var info = stat()
        let path = "\(folder(configDirectory: configDirectory))/\(BoxClaudeLogin.fileName)"
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    /// The hint for a launch of `agent` in `wall`: only Claude, only in
    /// the Linux micro-VM (the one wall that shares the folder), and only
    /// while no login file is there.
    static func hint(agent: BoxAgentLogin?, wall: BoxWall, configDirectory: URL) -> String? {
        guard wall == .linux, agent == .claude,
            hasLogin(configDirectory: configDirectory) == false
        else { return nil }
        return signInHint
    }

    /// Deletes Claude's login file from the shared folder, unopened. True
    /// when there was one.
    static func signOut(configDirectory: URL) -> Result<Bool, CommandFailure> {
        let path = "\(folder(configDirectory: configDirectory))/\(BoxClaudeLogin.fileName)"
        if unlink(path) == 0 { return .success(true) }
        if errno == ENOENT || errno == ENOTDIR { return .success(false) }
        return .failure(CommandFailure("could not remove Claude's login from \(DisplayedText.field(path)): \(String(cString: strerror(errno)))"))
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

    /// `rv auth claude logout`: the shared login and any token an earlier
    /// rv kept. One line for stdout.
    static func logout(environment: SecretsEnvironment) -> Result<String, CommandFailure> {
        forgetHeldToken(environment: environment).flatMap { forgot in
            signOut(configDirectory: environment.configDirectory).map { signedOut in
                var text = signedOut
                    ? "Signed out of Claude in every box (rv deleted the login without opening it).\n"
                    : "No Claude login was in rv's boxes.\n"
                if forgot { text += "Removed the Claude token an earlier rv kept.\n" }
                return text
            }
        }
    }
}
