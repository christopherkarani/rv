import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVPolicy
import RVSecrets
import RVTheme

/// `rv keys remove stripe` as the approved page draws it
/// (https://claude.ai/artifact/8BPVYxVbq3LwJcGBQSe4oE, 22 Dec 2026): who
/// uses the key and what stops, one question, Touch ID, what happened, and
/// the provider's page, where the key still works until it is deleted there.
/// A service goes whole: GitHub's one login leaves git, gh and the API
/// together. `forget`, `rm` and `delete` are the same command.
///
/// No undo: an undo would keep the value somewhere after "Gone", and
/// nothing guarantees it is deleted at minute ten (the CLI has no timer,
/// rvd keeps no secrets job).
enum KeysRemoveRun {
    static var command: String { "\(CommandVocabulary.Command.keys.invocation) remove" }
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
        if watchesStore, SecretsRun.ownItem(secret) != nil { return .loseItOnNextCall }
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

    // MARK: What goes

    /// The keys one word means.
    struct Pick: Equatable {
        var service: KeyService
        /// Go on a plain yes.
        var secrets: [SecretDefinition]
        /// The live key beside a test one: goes only when said.
        var live: [SecretDefinition] = []
    }

    /// A name in full means that key, and every name that reads the same
    /// stored value: they can't work without it. A service means all of its.
    static func pick(_ word: String, in secrets: [SecretDefinition]) -> Pick? {
        if let exact = secrets.first(where: { $0.name == word }) {
            return Pick(
                service: KeyBook.service(named: word),
                secrets: SecretsRun.ownItem(exact) == nil ? [exact] : secrets.filter { $0.source == exact.source })
        }
        guard let (service, mine) = KeysWordsRun.kept(word, in: secrets) else { return nil }
        let live = mine.filter { KeyPair.isLive($0.name) }, plain = mine.filter { KeyPair.isLive($0.name) == false }
        return live.isEmpty || plain.isEmpty
            ? Pick(service: service, secrets: mine) : Pick(service: service, secrets: plain, live: live)
    }

    /// How many values go: names that read one item are one key.
    static func count(_ secrets: [SecretDefinition]) -> Int { Set(secrets.map(KeyFacts.item)).count }

    /// `Stripe, test key`, `GitHub login`, `Linear key`.
    static func title(_ pick: Pick) -> String {
        let title = KeysBoard.field(pick.service.title)
        if pick.service.id == "github" { return "\(title) login" }
        if let note = pick.service.note { return "\(title), \(note)" }
        if pick.live.isEmpty == false { return "\(title), test key" }
        if pick.secrets.allSatisfy({ KeyPair.isLive($0.name) }) { return "\(title), live key" }
        let count = count(pick.secrets)
        return count == 1 ? "\(title) key" : "\(title), all \(count) keys"
    }

    // MARK: Run

    struct Seams: Sendable {
        var gate: KeysGate
        var ask: @Sendable (InkChoice) -> Int
        /// Touch ID or the password; returns the owner's approval.
        var confirm: @Sendable (String) async throws -> OwnerApproval
        /// Opens a page in the browser. False when it could not.
        var open: @Sendable (URL) -> Bool
        var around: KeyUsers.Around
        var watchesStore = KeysRemoveRun.storeIsWatched

        static func live(_ gate: KeysGate, home: HomeDirectory, configDirectory: URL) -> Seams {
            Seams(
                gate: gate, ask: { $0.ask() }, confirm: { try await OwnerConfirmation.check($0) },
                open: { MCPConnect.open($0); return true }, around: .live(home: home, configDirectory: configDirectory))
        }
    }

    /// Returns the exit code. Nothing changes before the yes and the owner check.
    static func run(
        _ word: String, secrets: SecretsEnvironment, steps: inout InkSteps, seams: Seams
    ) async -> Int32 {
        let ink = steps.ink
        let now = secrets.now()
        let state: KeysWordsRun.State
        switch KeysWordsRun.state(secrets, now: now) {
        case .failure(let failure):
            CommandContext.writeStderr(ink.error("rv can't read your keys: \(failure.message)", commands: ["rv doctor"]))
            return failure.exitCode
        case .success(let read): state = read
        }
        // A typo is caught before anything is asked of the owner.
        let found: Pick
        if let pick = pick(word, in: state.secrets) {
            found = pick
        } else {
            guard let meant = KeyTypo.settle(word, kept: state.secrets, gate: seams.gate, ink: ink, ask: seams.ask),
                let pick = pick(meant, in: state.secrets)
            else {
                CommandContext.writeStderr(KeyTypo.unknown(word, kept: state.secrets, ink: ink))
                return KeyNames.notFoundExitCode
            }
            found = pick
        }
        if let refusal = KeyOwnerGate.refusal(seams.gate, command: command) {
            CommandContext.writeStderr(refusal)
            return OwnerConfirmation.refusalExitCode
        }
        steps.margin = "  "
        steps.line()
        for line in about(found, state, seams: seams, ink: ink, now: now) { steps.line("  " + line) }
        steps.line()
        let answers = found.live.isEmpty ? ["Yes", "no"] : ["Yes", "the live one too", "no"]
        let answer = seams.ask(InkChoice(ink: ink, question: "Remove it?", answers: answers))
        guard answer < answers.count - 1 else {
            steps.line("  " + ink.detail("Nothing changed."))
            return 0
        }
        let going = answer == 1 ? found.secrets + found.live : found.secrets
        return await take(going, found, state: state, secrets: secrets, steps: &steps, seams: seams)
    }

    /// What goes and who uses it, before the question.
    static func about(_ pick: Pick, _ state: KeysWordsRun.State, seams: Seams, ink: Ink, now: Date) -> [String] {
        let ending = count(pick.secrets) == 1 ? pick.secrets.first.flatMap { state.facts[$0]?.ending } : nil
        var lines = [ink.name(title(pick)) + (ending.map { " " + ink.detail("ending \(KeysBoard.field($0))") } ?? "")]
        if pick.service.id != "github", count(pick.secrets) > 1 {
            for secret in pick.secrets { lines.append("  " + ink.detail(KeysBoard.field(secret.name))) }
        }
        let users = KeyUsers.read(
            pick.secrets, service: pick.service, all: state.secrets, use: state.use, projects: state.projects,
            around: seams.around, now: now)
        let who = users.lines(ink: ink)
        lines += who.map { "\(ink.warn(KeysBoard.triangle)) \($0)" }
        if pick.service.id == "github" { lines.append(ink.detail("Your own git and gh on this Mac keep working.")) }
        if who.isEmpty { lines.append(ink.detail("Nothing uses it.")) }
        return lines
    }

    private static func take(
        _ going: [SecretDefinition], _ pick: Pick, state: KeysWordsRun.State, secrets: SecretsEnvironment,
        steps: inout InkSteps, seams: Seams
    ) async -> Int32 {
        let ink = steps.ink
        let title = KeysBoard.field(pick.service.title)
        guard let approval = await KeyOwnerSteps.touch("remove your \(title) key", steps: &steps, confirm: seams.confirm) else {
            return OwnerConfirmation.refusalExitCode
        }
        steps.begin("Removing")
        // The secrets.json write records how the owner was checked (`authorized_by`).
        let removed = drop(going, secrets, by: .owner(approval))
        let dropped: SecretsRun.Dropped
        switch removed {
        case .failure(let failure):
            steps.finish { _ in .stopped("Not removed: \(failure.message)") }
            return failure.exitCode
        case .success(let done): dropped = done
        }
        guard dropped.stuck.isEmpty else {
            steps.finish { _ in .watched("rv no longer uses it, but \(SecretsPlace.store) wouldn't delete the value") }
            for item in dropped.stuck {
                steps.line("    " + ink.hint("Try again:", command: "rv secrets remove \(KeysBoard.field(item))"))
            }
            return 1
        }
        let words = gone(going, pick, state: state, seams: seams, now: secrets.now())
        steps.finish { _ in .done(words) }
        for secret in going where SecretsRun.ownItem(secret) == nil && secret.name != CodexChatGPTLogin.secretName {
            steps.line("  " + ink.detail("Its value stays at \(KeysBoard.field(secret.source.locator)); rv no longer uses it."))
        }
        for profile in dropped.profiles {
            steps.line(
                "  \(ink.warn(KeysBoard.triangle)) Profile \(KeysBoard.field(profile.id)) still lists it  "
                    + ink.detail("its launches fail until you take it out"))
        }
        after(going, pick, steps: &steps, seams: seams)
        return 0
    }

    private static func drop(
        _ going: [SecretDefinition], _ secrets: SecretsEnvironment, by authority: borrowing ChangeAuthority
    ) -> Result<SecretsRun.Dropped, CommandFailure> {
        let names = Set(going.map(\.name))
        let taken: Result<SecretsRun.Dropped, CommandFailure> = if names == [CodexChatGPTLogin.secretName] {
            // The sign-in keeps an item and an account file of its own.
            LoginCodexChatGPT.logout(environment: secrets).map { _ in SecretsRun.Dropped(secrets: going) }
        } else {
            SecretsRun.drop(names, environment: secrets, by: authority)
        }
        guard case .success = taken else { return taken }
        // The next box would take the GitHub login from gh again.
        if names.contains("GITHUB_TOKEN") { BoxGitHubPickup.markDeclined(configDirectory: secrets.configDirectory) }
        let live = Set(names.filter(KeyPair.isLive).map(KeyPair.base))
        if live.isEmpty == false {
            KeyProjects.update(secrets.configDirectory) { projects in
                for path in projects.projects.keys { projects.projects[path]?.live.removeAll(where: live.contains) }
            }
        }
        return taken
    }

    /// `Gone from this Mac. claude loses it at its next call.`
    static func gone(_ going: [SecretDefinition], _ pick: Pick, state: KeysWordsRun.State, seams: Seams, now: Date) -> String {
        var text = "Gone from this Mac"
        if pick.service.id == "github", going.count > 1 {
            text += going.count == 2 ? ", both uses" : going.count == 3 ? ", all three uses" : ", all \(going.count) uses"
        }
        let fates = Set(going.map { runningAgents($0, watchesStore: seams.watchesStore) })
        if fates.contains(.keepItUntilTheyStop) { return text + ". Agents already running keep it until they stop." }
        if fates.contains(.loseItAtNextRefresh) { return text + ". Running agents lose it at their next refresh." }
        let users = KeyUsers.read(
            going, service: pick.service, all: state.secrets, use: state.use, projects: KeyProjects(), around: seams.around, now: now)
        guard users.now.isEmpty == false else { return text }
        let one = users.now.count == 1
        return text + ". \(MCPAdoptText.spelledList(users.now)) \(one ? "loses" : "lose") it at \(one ? "its" : "their") next call."
    }

    /// The key still works at the provider, and how to have one back.
    private static func after(_ going: [SecretDefinition], _ pick: Pick, steps: inout InkSteps, seams: Seams) {
        let ink = steps.ink, service = pick.service
        let typed = KeysBoard.typed(service)
        if service.id == "chatgpt" {
            steps.line()
            steps.line("  " + MCPGlance.hint("rv codex", "sign in again", ink))
            return
        }
        // GitHub's login is most often gh's own, which this Mac still needs.
        let live = going.contains { KeyPair.isLive($0.name) }
        if service.id != "github", let url = service.url(live: live) {
            let title = KeysBoard.field(service.title)
            steps.line()
            steps.line(ink.bar(.warn, "\(ink.warn(KeysBoard.triangle)) It still works at \(title) until you delete it there"))
            let choice = InkChoice(
                ink: ink, question: "Open \(MCPAddServerText.possessive(title)) key page?", answers: ["Yes", "no"], lead: ink.bar(.warn, "  "))
            if seams.ask(choice) == 0 {
                steps.finish { _ in
                    seams.open(url) ? .done("Opened \(MCPAddServerText.possessive(title)) key page")
                        : .watched("rv couldn't open it: \(url.absoluteString)")
                }
            }
        }
        steps.line()
        steps.line("  " + MCPGlance.hint("rv keys add \(typed)", "put one back", ink))
    }

    // MARK: No name

    /// What there is to pick from. A secrets.json rv can't read is said,
    /// never taken for "rv keeps no keys".
    static func kept(_ secrets: SecretsEnvironment) -> Result<[SecretDefinition], CommandFailure> {
        SecretsRun.configuration(secrets).map(\.secrets).mapError {
            CommandFailure("\(command): \($0.message)\n", exitCode: $0.exitCode)
        }
    }

    /// `rv keys remove` with no name off a terminal (a pipe, an agent):
    /// never a question, the exact commands instead.
    static func nameMissing(_ secrets: [SecretDefinition]) -> CLIUsageError {
        guard secrets.isEmpty == false else {
            return CLIUsageError("Name the key to remove. rv keeps no keys yet.", examples: [listCommand])
        }
        return CLIUsageError("Name the key to remove.", examples: services(secrets).prefix(8).map { "\(command) \(KeysBoard.typed($0))" })
    }

    static func services(_ secrets: [SecretDefinition]) -> [KeyService] {
        var seen = Set<String>()
        return secrets.map { KeyBook.service(named: $0.name) }.filter { seen.insert($0.id).inserted }
    }

    /// The picker over what rv keeps: `◆ rv keys remove  pick a key`.
    static func choose(_ secrets: [SecretDefinition], ink: Ink, width: Int) -> String? {
        CommandContext.writeStdout(ink.header(
            "keys remove", note: "pick a key", right: "↑↓ move  ⏎ remove  esc", width: width) + "\n\n")
        let services = services(secrets)
        let items = services.map { service in
            InkPicker.Item(
                row: KeysBoard.field(service.title), search: service.title,
                preview: ["  " + ink.detail("rv says who uses it and asks before it removes anything.")])
        }
        return InkPicker(ink: ink).run(items).map { services[$0].typed }
    }
}

struct KeysRemove: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "remove",
        abstract: "Remove a key from rv, as the owner. Says who uses it and what stops, first.",
        discussion: """
            Only you can run it, in your own terminal, with Touch ID or your password:
              rv keys remove stripe
            A service's word or a key's own name both work. A name rv does not keep exits 2 and
            names the closest one. A value rv stored is deleted; one in 1Password, Vault or
            another store stays there, unused by rv.
            """,
        aliases: ["forget", "rm", "delete"]
    )

    @Argument(help: "The key to remove: stripe, or its name. Left out at your terminal, rv lets you pick one.") var name: String?

    func run() async throws {
        let home = try CommandContext.requireHome(command: "keys remove")
        let secrets = SecretsEnvironment.live(home: home)
        let environment = CLIProcess.environment()
        let screen = ProtectScreen(ctx: CommandContext.current(command: "keys", json: false, robot: false, plain: false, noColor: false))
        let chosen: String
        if let name {
            chosen = name
        } else {
            let kept: [SecretDefinition]
            switch KeysRemoveRun.kept(secrets) {
            case .success(let found): kept = found
            case .failure(let failure):
                CommandContext.writeStderr(failure.message)
                throw ExitCode(failure.exitCode)
            }
            guard kept.isEmpty == false, CLIProcess.context == nil, InkPicker.available(environment: environment) else {
                throw KeysRemoveRun.nameMissing(kept)
            }
            guard let picked = KeysRemoveRun.choose(kept, ink: screen.ink, width: screen.width) else {
                CommandContext.writeStdout("  Nothing changed.\n")
                return
            }
            chosen = picked
        }
        var steps = screen.steps()
        let gate = KeyOwnerSteps.live(environment: environment).gate
        let code = await KeysRemoveRun.run(
            chosen, secrets: secrets, steps: &steps,
            seams: .live(gate, home: home, configDirectory: secrets.configDirectory))
        if code != 0 { throw ExitCode(code) }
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
        if environment.resolver.version(KeysRemoveRun.ownSource(name)) != nil { return nil }
        let names = configuration.secrets.map(\.name)
        guard KeyNames.suggestion(for: name, among: names) != nil else { return nil }
        return KeyNames.unknown(name, among: names, list: KeysRemoveRun.listCommand)
    }
}
