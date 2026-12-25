#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVFileStore
import RVHistory
import RVIsolation
import RVPolicy
import RVSecrets

/// `rv auth codex login`: Codex's own ChatGPT sign-in, held by rv
/// (pieces 3.2, 3.3). rv runs the official `codex login` with `CODEX_HOME`
/// set to an rv-owned folder, takes the refresh token from the file it
/// writes there, keeps it in the key store and deletes the file. The
/// user's `~/.codex` is never read. From then on rv is the only refresher:
/// the gateway mints access tokens from that refresh token, writes a
/// rotated one back before using the new access token, and boxes get a
/// stand-in `auth.json` holding placeholders.
enum LoginCodexChatGPT {
    static let intro = "rv signs in to ChatGPT for Codex once, with Codex's own sign-in, in rv's own folder "
        + "(never ~/.codex). rv keeps the login and refreshes it; boxes get a stand-in."

    /// Runs the sign-in and stores it. `run` runs `codex` with these
    /// arguments and extra environment in this terminal. `intro` is the
    /// explaining line `rv auth codex login` starts with; the first
    /// `rv codex` goes straight to its spinner.
    static func connect(
        environment: SecretsEnvironment, deviceCode: Bool, atTerminal: Bool, intro showsIntro: Bool = true,
        variables: [String: String] = ProcessInfo.processInfo.environment,
        run: (String, [String], [String: String]) -> Int32? = runInTerminal, say: (String) -> Void
    ) -> Result<String, CommandFailure> {
        guard atTerminal else {
            return .failure(CommandFailure(
                "the ChatGPT sign-in needs a terminal; run rv auth codex login at one, "
                    + "or use an API key: rv auth codex login --api-key --stdin"))
        }
        let home = CodexChatGPTLogin.signInHome(configDirectory: environment.configDirectory)
        guard prepare(home) else {
            return .failure(CommandFailure("rv could not make its sign-in folder \(DisplayedText.field(home.path))"))
        }
        if showsIntro { say(intro + "\n") }
        let arguments = CodexChatGPTLogin.signInArguments(
            deviceCode: CodexChatGPTLogin.wantsDeviceCode(asked: deviceCode, environment: variables))
        guard let status = run("codex", arguments, ["CODEX_HOME": home.path]) else {
            return .failure(CommandFailure("codex is not on your PATH; install it, then run this again"))
        }
        guard status == 0 else {
            _ = CodexChatGPTLogin.takeSession(signInHome: home)
            return .failure(CommandFailure("`codex login` did not finish (exit \(status)); nothing was stored"))
        }
        switch CodexChatGPTLogin.takeSession(signInHome: home) {
        case .failure(let failure):
            return .failure(CommandFailure("\(failure.message); nothing was stored"))
        case .success(let session):
            return store(session, environment: environment)
        }
    }

    /// An owner-only folder that is not a link; a stale `auth.json` from an
    /// earlier sign-in that stopped halfway is removed first.
    static func prepare(_ home: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch { return false }
        var info = stat()
        guard lstat(home.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
            return false
        }
        _ = chmod(home.path, 0o700)
        _ = unlink(home.appendingPathComponent("auth.json").path)
        return true
    }

    /// The refresh token goes to the key store first, then the account
    /// record, then the definition: a definition never names an item
    /// that was not written.
    static func store(_ session: CodexChatGPTLogin.Session, environment: SecretsEnvironment) -> Result<String, CommandFailure> {
        guard let account = session.account, let definition = CodexChatGPTLogin.definition() else {
            return .failure(CommandFailure("Codex's sign-in file has no usable account id; nothing was stored"))
        }
        let current: SecretsConfiguration
        switch SecretsRun.configuration(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): current = loaded
        }
        var updated = current
        updated.secrets.removeAll { $0.name == definition.name }
        updated.secrets.append(definition)
        switch SecretsConfiguration.decode(updated.encoded()) {
        case .failure(let error): return .failure(CommandFailure(error.message))
        case .success(let normalized): updated = normalized
        }
        if let reason = environment.managed.invalidReason {
            return .failure(CommandFailure("organization policy is invalid: \(reason)"))
        }
        if let stored = updated.secret(named: definition.name),
            let reason = SecretOrganizationRules.violation(stored, policy: environment.managed.policy)
        {
            return .failure(CommandFailure("organization policy: \(reason)"))
        }
        let item = CodexChatGPTLogin.refreshItem
        // A sign-in rv already holds is replaced; a first one is recorded
        // when its definition is written.
        let value = Data(session.refreshToken.utf8)
        let notStored = CommandFailure(
            "could not store the ChatGPT login \(SecretKeychainWriter.storeFailureSuffix); nothing else was changed")
        if current.secret(named: definition.name) == nil {
            guard environment.keychain.store(item.service, item.account, value) else { return .failure(notStored) }
        } else if case .failure(let failure) = KeySwap.store(
            value, for: definition.name, item: item, environment: environment, by: .unasked(.keyCommand),
            notStored: notStored)
        {
            return .failure(failure)
        }
        guard OwnerOnlyFile.write(account.encoded, to: CodexChatGPTLogin.accountFile(configDirectory: environment.configDirectory))
        else {
            return .failure(CommandFailure("stored the login, but rv could not write its account record; run this again"))
        }
        if updated != current,
            case .failure(let error) = updated.write(configDirectory: environment.configDirectory, by: .unasked(.keyCommand))
        {
            return .failure(SecretsRun.failure(error))
        }
        // A new refresh token lifts any block recorded against the old one.
        _ = OAuthRefreshBlock.clear(item, configDirectory: environment.configDirectory)
        let plan = account.planType.map { " (\($0))" } ?? ""
        return .success("Connected Codex (ChatGPT sign-in\(plan)). rv refreshes it; boxes get a stand-in.\n")
    }

    /// The account record of the held sign-in, made again from a freshly
    /// minted access token when it is gone (a sign-in from an rv that kept
    /// none, or a file removed since). Nil when rv holds no sign-in, or the
    /// record cannot be made: then `say` gets one line, because both Codex
    /// and OpenCode boxes start without the sign-in.
    ///
    /// A sign-in ChatGPT refused (rv's recorded block on its refresh token)
    /// is nil with one line too: the box starts without it rather than not
    /// at all, since its token could never be minted.
    static func account(
        configuration: SecretsConfiguration, environment: SecretsEnvironment, sayRefused: Bool = true,
        say: (String) -> Void
    ) -> CodexChatGPTLogin.Account? {
        if refused(configuration: configuration, environment: environment) {
            if sayRefused {
                say("\(CommandVocabulary.Glyph.watched.rawValue) \(refusedWords), so boxes start without it; "
                    + "sign in once more: rv auth codex login\n")
            }
            return nil
        }
        if let stored = CodexChatGPTLogin.storedAccount(configDirectory: environment.configDirectory) { return stored }
        guard let definition = configuration.secret(named: CodexChatGPTLogin.secretName) else { return nil }
        let release = SecretRelease(resolver: environment.resolver, managed: environment.managed, now: environment.now)
        if case .success(let released) = release.release([definition], to: .cage),
            let value = released.first?.value, let account = CodexChatGPTLogin.account(fromReleased: value),
            OwnerOnlyFile.write(account.encoded, to: CodexChatGPTLogin.accountFile(configDirectory: environment.configDirectory))
        {
            return account
        }
        say("\(CommandVocabulary.Glyph.watched.rawValue) Your ChatGPT sign-in has lost its account record, so boxes start without it; "
            + "sign in once more: rv auth codex login\n")
        return nil
    }

    static let refusedWords = "ChatGPT no longer accepts the sign-in rv holds"

    /// True when rv holds a ChatGPT sign-in whose refresh ChatGPT refused
    /// (rv's recorded block): it can't be used until signed in again.
    static func refused(configuration: SecretsConfiguration, environment: SecretsEnvironment) -> Bool {
        configuration.secret(named: CodexChatGPTLogin.secretName) != nil
            && OAuthRefreshBlock.needsSignIn(CodexChatGPTLogin.refreshItem, configDirectory: environment.configDirectory)
    }

    /// Codex with no login it can use: a refused ChatGPT sign-in and no
    /// API key. A box would only retry ChatGPT for half a minute and end
    /// on a 401, with rv's line long scrolled away (20 Dec, build 19), so
    /// the start stops here instead. Nil when Codex has a login.
    static func codexRefusal(held: [String], refused: Bool) -> BoxRefusal? {
        let logins = [CodexChatGPTLogin.secretName, BoxAgentHeldLogin.codexAPIKey.secretName]
        guard refused, held.contains(where: logins.contains) == false else { return nil }
        return BoxRefusal(
            why: "\(refusedWords), so Codex can't work in a box.",
            fix: "sign in once more: rv auth codex login")
    }

    /// Removes the held sign-in: its definition, refresh token and account record.
    static func logout(environment: SecretsEnvironment) -> Result<String?, CommandFailure> {
        let current: SecretsConfiguration
        switch SecretsRun.configuration(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): current = loaded
        }
        let account = CodexChatGPTLogin.accountFile(configDirectory: environment.configDirectory)
        let had = current.secret(named: CodexChatGPTLogin.secretName) != nil
            || FileManager.default.fileExists(atPath: account.path)
        guard had else { return .success(nil) }
        var updated = current
        updated.secrets.removeAll { $0.name == CodexChatGPTLogin.secretName }
        if updated != current,
            case .failure(let error) = updated.write(configDirectory: environment.configDirectory, by: .tightening("sign-in removed"))
        {
            return .failure(SecretsRun.failure(error))
        }
        let item = CodexChatGPTLogin.refreshItem
        // The account file stays until the token is gone, so a second logout
        // tries again.
        guard environment.keychain.delete(item.service, item.account) else {
            return .failure(CommandFailure(
                "could not delete the ChatGPT sign-in from \(SecretKeychain.storeName); run rv auth codex logout again"))
        }
        _ = unlink(account.path)
        return .success("Disconnected Codex (ChatGPT sign-in).\n")
    }

    /// `codex` in this terminal with `extra` over rv's environment. The
    /// browser sign-in runs behind rv's spinner (`LoginCodexSignInScreen`);
    /// the device-code one keeps this terminal's stdio, since the person
    /// must read its code.
    static func runInTerminal(_ executable: String, _ arguments: [String], _ extra: [String: String]) -> Int32? {
        var variables = ProcessInfo.processInfo.environment
        let searched = LoginAgentSignIn.searchDirectories(path: variables["PATH"] ?? "")
        guard let path = searched.lazy.map({ ($0 as NSString).appendingPathComponent(executable) })
            .first(where: { access($0, X_OK) == 0 })
        else { return nil }
        variables.merge(extra) { _, new in new }
        if arguments.contains("--device-auth") {
            return LoginForegroundSpawn.run(path: path, arguments: arguments, environment: variables)
        }
        return LoginCodexSignInScreen.run(path: path, arguments: arguments, environment: variables)
    }
}
