import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVSecrets
import RVTheme

/// `rv keys forget NAME` (v6b "Forget, with a safety net", with Q1's name):
/// the owner removes a key from rv, and rv says what happens to agents
/// already running with it. A name rv does not keep is a typo, caught
/// before anything is asked or changed.
///
/// No undo: an undo would keep the value somewhere after "Forgot", and
/// nothing guarantees it is deleted at minute ten (the CLI has no timer,
/// rvd keeps no secrets job). See the lane note.
enum KeysForgetRun {
    static var command: String { "\(CommandVocabulary.Command.keys.invocation) forget" }
    static var listCommand: String { CommandVocabulary.Command.keys.invocation }

    /// What happens to agents already running with the key, as far as rv
    /// honestly knows. No count: no one place knows how many `rv run`s and
    /// workspaces hold a stand-in right now.
    enum RunningAgents: Equatable {
        /// Their gateway watches rv's own store item (the Keychain on
        /// macOS), sees it gone on the next call, finds no definition and
        /// drops the stand-in.
        case loseItOnNextCall
        /// Their gateway re-reads the key on a timer (`refresh`, OAuth,
        /// AWS) and drops the stand-in then.
        case loseItAtNextRefresh
        /// Nothing re-reads it: an environment variable is already in the
        /// agent's environment, and an unwatched source is never asked again.
        case keepItUntilTheyStop
    }

    /// `watchesStore`: the gateway's store probe sees a deleted item (the
    /// macOS Keychain's modification date; the Linux Secret Service has none).
    static func runningAgents(_ secret: SecretDefinition, watchesStore: Bool) -> RunningAgents {
        if case .environment = secret.delivery { return .keepItUntilTheyStop }
        if watchesStore, secret.source == ownSource(secret.name) { return .loseItOnNextCall }
        if case .awsSigV4 = secret.delivery { return .loseItAtNextRefresh }
        if case .oauth = secret.source { return .loseItAtNextRefresh }
        return secret.refresh == nil ? .keepItUntilTheyStop : .loseItAtNextRefresh
    }

    static var storeIsWatched: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    static func ownSource(_ name: String) -> SecretSource {
        .keychain(service: SecretKeychain.service, account: name)
    }

    /// `✓ Forgot NAME · …`, where a value rv did not store stays, the
    /// profiles that still list it, and the list of what is left.
    static func forgotText(_ secret: SecretDefinition, running: RunningAgents, profiles: [String]) -> String {
        let name = DisplayedText.field(secret.name)
        let agents = switch running {
        case .loseItOnNextCall: "running agents lose it on their next call"
        case .loseItAtNextRefresh: "running agents lose it at their next refresh"
        case .keepItUntilTheyStop: "agents already running keep it until they stop"
        }
        var lines = ["\(CommandVocabulary.Glyph.done.rawValue) Forgot \(name) · \(agents)"]
        if secret.source != ownSource(secret.name) {
            lines.append("  Its value stays at \(DisplayedText.field(secret.source.locator)); rv no longer uses it.")
        }
        if profiles.isEmpty == false {
            lines.append(
                "  Profiles \(profiles.map(DisplayedText.field).joined(separator: ", ")) still list it; "
                    + "their launches fail until you take it out.")
        }
        lines.append("\(CommandVocabulary.Glyph.next.rawValue) \(listCommand)")
        return lines.joined(separator: "\n") + "\n"
    }

    /// secrets.json as this command reads it: one that can't be read is
    /// said, never taken for "rv keeps no keys".
    private static func configuration(_ secrets: SecretsEnvironment) -> Result<SecretsConfiguration, CommandFailure> {
        SecretsRun.configuration(secrets).mapError {
            CommandFailure("\(command): \($0.message)\n", exitCode: $0.exitCode)
        }
    }

    /// The names to pick from.
    static func names(_ secrets: SecretsEnvironment) -> Result<[String], CommandFailure> {
        configuration(secrets).map { $0.secrets.map(\.name) }
    }

    /// The key as on file now, or the typo line and exit 2.
    static func lookUp(_ name: String, secrets: SecretsEnvironment) -> Result<SecretDefinition, CommandFailure> {
        switch configuration(secrets) {
        case .failure(let failure):
            return .failure(failure)
        case .success(let configuration):
            guard let secret = configuration.secret(named: name) else {
                return .failure(CommandFailure(
                    KeyNames.unknown(name, among: configuration.secrets.map(\.name), list: listCommand),
                    exitCode: KeyNames.notFoundExitCode))
            }
            return .success(secret)
        }
    }

    /// `rv keys forget NAME`: the name, the terminal, the owner, then the
    /// same removal as `rv secrets remove` (definition first, recorded in
    /// the audit log, then rv's own store item). Returns the exit code.
    static func run(
        name: String, secrets: SecretsEnvironment, owner: KeyOwnerSteps, watchesStore: Bool = storeIsWatched
    ) async -> Int32 {
        // A typo is caught before the owner is asked anything.
        if case .failure(let failure) = lookUp(name, secrets: secrets) {
            CommandContext.writeStderr(failure.message)
            return failure.exitCode
        }
        if let refusal = KeyOwnerGate.refusal(owner.gate, command: command) {
            CommandContext.writeStderr(refusal)
            return OwnerConfirmation.refusalExitCode
        }
        let shown = DisplayedText.field(name)
        guard case .approved(let approval) = await owner.approve(
            question: "  Forget \(shown)? ⏎ ", summary: "forget \(name)")
        else {
            CommandContext.writeStdout(KeyOwnerGate.nothingChanged)
            return OwnerConfirmation.refusalExitCode
        }
        // Read again: secrets.json may have changed while the owner was asked.
        let secret: SecretDefinition
        switch lookUp(name, secrets: secrets) {
        case .failure(let failure):
            CommandContext.writeStderr(failure.message)
            return failure.exitCode
        case .success(let current): secret = current
        }
        if case .failure(let failure) = SecretsRun.remove(name: name, environment: secrets, by: .owner(approval)) {
            CommandContext.writeStderr("\(command): \(failure.message)\n")
            return failure.exitCode
        }
        let profiles = SecretsRun.profiles(secrets).filter { $0.secrets.contains(name) }.map(\.id)
        CommandContext.writeStdout(forgotText(
            secret, running: runningAgents(secret, watchesStore: watchesStore), profiles: profiles))
        return 0
    }
}

struct KeysForget: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "forget",
        abstract: "Remove a key from rv, as the owner. Says what happens to agents already running.",
        discussion: """
            Only you can run it, in your own terminal, with Touch ID or your password:
              rv keys forget STRIPE_KEY
            A name rv does not keep exits 2 and names the closest one. A value rv stored is
            deleted; one in 1Password, Vault or another store stays there, unused by rv.
            """
    )

    @Argument(help: "The key to forget. Left out at your terminal, rv lets you pick one.") var name: String?

    func run() async throws {
        let home = try CommandContext.requireHome(command: "keys forget")
        let secrets = SecretsEnvironment.live(home: home)
        let chosen: String
        if let name {
            chosen = name
        } else {
            let names: [String]
            switch KeysForgetRun.names(secrets) {
            case .success(let found): names = found
            case .failure(let failure):
                CommandContext.writeStderr(failure.message)
                throw ExitCode(failure.exitCode)
            }
            let environment = CLIProcess.environment()
            guard names.isEmpty == false, CLIProcess.context == nil, InkPicker.available(environment: environment) else {
                throw KeysForgetRun.nameMissing(names)
            }
            guard let picked = KeysForgetRun.pick(names, palette: CommandContext.current(command: "keys", json: false, robot: false, plain: false, noColor: false).appearance.palette) else {
                CommandContext.writeStdout("  Nothing changed.\n")
                return
            }
            chosen = picked
        }
        let code = await KeysForgetRun.run(
            name: chosen, secrets: secrets, owner: .live(environment: CLIProcess.environment()))
        if code != 0 { throw ExitCode(code) }
    }
}

extension KeysForgetRun {
    /// `rv keys forget` with no name off a terminal (a pipe, an agent):
    /// never a question, the exact commands instead.
    static func nameMissing(_ names: [String]) -> CLIUsageError {
        guard names.isEmpty == false else {
            return CLIUsageError("Name the key to forget. rv keeps no keys yet.", examples: [listCommand])
        }
        return CLIUsageError(
            "Name the key to forget.",
            examples: names.prefix(8).map { "\(command) \(DisplayedText.field($0))" })
    }

    /// The picker over key names: ` rv  keys forget  pick a key`.
    static func pick(_ names: [String], palette: Palette) -> String? {
        let ink = Ink(palette)
        let width = min(80, terminalColumns(isTerminal: true))
        CommandContext.writeStdout(ink.header(
            "keys forget", note: "pick a key", right: "↑↓ move  ⏎ forget  esc", width: width) + "\n\n")
        let items = names.map { name in
            InkPicker.Item(
                row: DisplayedText.field(name), search: name,
                preview: ["  " + ink.detail("Touch ID or your password comes next; nothing is forgotten before.")])
        }
        return InkPicker(ink: ink).run(items).map { names[$0] }
    }
}

/// The typo check `rv secrets remove` gained: a name with no definition,
/// close to one rv keeps, and no item in rv's store is a typo, not a
/// delete (it used to say "Deleted" and exit 0).
///
/// The store is asked only for the item's metadata (`resolver.version`),
/// never its value. No answer is "unknown", not "absent": the Linux Secret
/// Service has no metadata read and a locked Keychain gives none, so a name
/// with nothing close to it is removed as before, and a stray item with no
/// definition is still cleaned up.
enum SecretsRemoveCheck {
    static func refusal(name: String, environment: SecretsEnvironment) -> String? {
        guard case .success(let configuration) = SecretsRun.configuration(environment),
            configuration.secret(named: name) == nil
        else { return nil }
        if environment.resolver.version(KeysForgetRun.ownSource(name)) != nil { return nil }
        let names = configuration.secrets.map(\.name)
        guard KeyNames.suggestion(for: name, among: names) != nil else { return nil }
        return KeyNames.unknown(name, among: names, list: KeysForgetRun.listCommand)
    }
}
