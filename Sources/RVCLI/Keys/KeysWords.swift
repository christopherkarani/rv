import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVPolicy
import RVSecrets
import RVTheme

/// `rv keys stripe`, `rv keys stripe allow refunds`, `rv keys stripe live`:
/// the words after `rv keys` when they name a key.
enum KeysWordsRun {
    enum Ask: Equatable {
        case page
        /// `refunds`, or a rule as the gateway writes it.
        case permit(String)
        /// Agents in this project get the live key (true) or the test one.
        case live(Bool)
    }

    static func ask(_ words: [String]) -> Ask? {
        guard let verb = words.first?.lowercased() else { return .page }
        let rest = words.dropFirst().joined(separator: " ")
        switch verb {
        case "allow" where rest.isEmpty == false: return .permit(rest)
        case "live" where rest.isEmpty: return .live(true)
        case "test" where rest.isEmpty: return .live(false)
        default: return nil
        }
    }

    /// The kept keys `word` means: a service's, or one by its name.
    static func kept(_ word: String, in secrets: [SecretDefinition]) -> (service: KeyService, secrets: [SecretDefinition])? {
        if let service = KeyBook.find(word) {
            let mine = secrets.filter { KeyBook.service(named: $0.name).id == service.id }
            if mine.isEmpty == false { return (service, mine) }
        }
        let own = secrets.filter { KeyBook.service(named: $0.name).id == word.lowercased() }
        if let first = own.first { return (KeyBook.service(named: first.name), own) }
        let named = secrets.filter { KeyPair.base($0.name).lowercased() == KeyPair.base(word).lowercased() }
        guard let first = named.first else { return nil }
        return (KeyBook.service(named: first.name), named)
    }

    struct State {
        var secrets: [SecretDefinition]
        var report: KeysGlance.Report
        var use: KeyUse
        var projects: KeyProjects
        var facts = KeyFacts()
    }

    /// Everything the screens read: secrets.json, a month of logged calls
    /// and the projects rv knows. No value.
    static func state(_ secrets: SecretsEnvironment, now: Date) -> Result<State, CommandFailure> {
        SecretsRun.configuration(secrets).map { configuration in
            let events = AuditLedger(configDirectory: secrets.configDirectory).events(AuditFilter(
                since: now.addingTimeInterval(-KeysGlance.window), kinds: [AuditEventKind.secretUse.rawValue]))
            return State(
                secrets: configuration.secrets,
                report: KeysGlance.report(configuration.secrets, events: events, now: now),
                use: KeyUse.read(configuration.secrets, events: events, now: now),
                projects: KeyProjects.load(secrets.configDirectory) ?? KeyProjects(),
                facts: KeyFacts.load(secrets.configDirectory))
        }
    }

    /// Bare `rv keys`: the project's list inside one, then the others;
    /// every login elsewhere.
    static func screen(
        _ state: State, directory: URL, home: URL, ink: Ink, width: Int, now: Date
    ) -> [String] {
        let kept = Set(state.secrets.map(\.name))
        switch ProjectKeys.find(from: directory, home: home) {
        case .found(let project) where project.keys.isEmpty == false:
            return ProjectKeysScreen.lines(projectScreen(project, state, now), ink: ink, width: width)
        case .unreadable(let file, let why):
            return KeysBoard.lines(board(state, kept, now), ink: ink, width: width) + ["", unreadable(file, why, ink)]
        case .found, .none:
            return KeysBoard.lines(board(state, kept, now), ink: ink, width: width)
        }
    }

    /// The same list for the screen that stays open.
    static func list(
        _ state: State, directory: URL, home: URL, ink: Ink, width: Int, now: Date
    ) -> (header: String, lines: [KeysBoard.Line]) {
        let board = board(state, Set(state.secrets.map(\.name)), now)
        var last: [KeysBoard.Line] = []
        switch ProjectKeys.find(from: directory, home: home) {
        case .found(let project) where project.keys.isEmpty == false:
            let screen = projectScreen(project, state, now)
            return (ProjectKeysScreen.header(screen, ink: ink, width: width), ProjectKeysScreen.rows(screen, ink: ink, width: width))
        case .unreadable(let file, let why): last = [.init(text: unreadable(file, why, ink)), .init(text: "")]
        case .found, .none: break
        }
        return (KeysBoard.header(board, ink: ink, width: width), KeysBoard.rows(board, ink: ink) + last)
    }

    private static func projectScreen(_ project: ProjectKeys, _ state: State, _ now: Date) -> ProjectKeysScreen.Screen {
        ProjectKeysScreen.screen(
            project, secrets: state.secrets, report: state.report, use: state.use, noted: state.projects.projects[project.root.path],
            inFiles: ProjectKeysScreen.inFiles(project), facts: state.facts, now: now)
    }

    private static func unreadable(_ file: URL, _ why: String, _ ink: Ink) -> String {
        ink.bar(.warn, "\(ink.warn(KeysBoard.triangle)) \(KeysBoard.field(file.lastPathComponent)) here can't be read  \(ink.detail(KeysBoard.field(why)))")
    }

    private static func board(_ state: State, _ kept: Set<String>, _ now: Date) -> KeysBoard.Board {
        KeysBoard.board(
            state.secrets, report: state.report, use: state.use, facts: state.facts,
            projects: state.projects.boards(kept: kept), now: now)
    }

    /// `endings`: the person is at their own terminal, so the last four
    /// characters may show. An agent or a pipe never gets them.
    static func input(
        _ service: KeyService, _ mine: [SecretDefinition], _ state: State, around: KeyUsers.Around, endings: Bool, now: Date
    ) -> KeyPage.Input {
        let needs = state.report.keys.filter { row in mine.contains { $0.name == row.name } }
            .compactMap { KeysBoard.need($0, service: service, note: "", use: state.use[$0.name]) }
        return KeyPage.Input(
            service: service, secrets: mine, use: state.use, facts: state.facts, endings: endings, needs: needs,
            users: KeyUsers.read(
                mine, service: service, all: state.secrets, use: state.use, projects: state.projects, around: around, now: now))
    }

    // MARK: The command

    static func run(_ words: [String], format: FormatFlags) async throws {
        let ctx = CommandContext.current(command: "keys", format: format)
        let home = try ctx.requireHome()
        let environment = SecretsEnvironment.live(home: home)
        let now = Date()
        let state: State
        switch Self.state(environment, now: now) {
        case .failure(let failure): try ctx.failError("\(failure.message)", exitCode: failure.exitCode)
        case .success(let read): state = read
        }
        if ctx.explicitRobot, words.isEmpty { return ctx.writeStdout(try RobotJSON.encode(state.report, options: .pretty)) }
        let screen = ProtectScreen(ctx: ctx)
        var steps = screen.steps()
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let homeURL = URL(fileURLWithPath: home.rawValue, isDirectory: true)
        if case .found(let project) = ProjectKeys.find(from: directory, home: homeURL) {
            KeyProjects.see(project.root, environment.configDirectory, now: now)
        }
        let gate = KeysGate.decide(
            interactive: KeysTerminal.current().isInteractive(),
            agents: AgentHostMarkers.callingHosts(in: CLIProcess.environment()), ci: ctx.tty.ci)
        // At the person's own terminal the screen stays open; else it prints.
        let stays = gate == .open && screen.animate && InkPicker.available(environment: CLIProcess.environment())
        guard var word = words.first else {
            if gate == .open {
                // Written or not, the screen below is the answer.
                _ = EnvSchema.offer(
                    from: directory, home: homeURL, configDirectory: environment.configDirectory, ink: screen.ink,
                    say: { steps.row($0) }, ask: { $0.ask() })
            }
            if stays {
                let code = await KeysOpen.run(opening: nil, home: home, secrets: environment, directory: directory, screen: screen)
                if code != 0 { throw ExitCode(code) }
                return
            }
            for line in Self.screen(state, directory: directory, home: homeURL, ink: screen.ink, width: screen.width, now: now) {
                steps.row(line)
            }
            return
        }
        if kept(word, in: state.secrets) == nil, KeyBook.find(word) == nil,
            let meant = KeyTypo.settle(word, kept: state.secrets, gate: gate, ink: screen.ink, ask: { $0.ask() })
        {
            word = meant
        }
        guard let (service, mine) = kept(word, in: state.secrets) else {
            if let service = KeyBook.find(word) {
                try ctx.fail(screen.ink.error(
                    "rv keeps no \(service.title) key yet", commands: ["rv keys add \(service.id)"]),
                    exitCode: KeyNames.notFoundExitCode)
            }
            try ctx.fail(KeyTypo.unknown(word, kept: state.secrets, ink: screen.ink), exitCode: KeyNames.notFoundExitCode)
        }
        guard let ask = ask(Array(words.dropFirst())) else {
            let typed = KeysBoard.typed(service)
            try ctx.fail(
                screen.ink.error("rv doesn't know that one", commands: ["rv keys \(typed)", "rv keys \(typed) allow refunds"]))
        }
        switch ask {
        case .page:
            if ctx.explicitRobot {
                let rows = state.report.keys.filter { row in mine.contains { $0.name == row.name } }
                return ctx.writeStdout(try RobotJSON.encode(rows, options: .pretty))
            }
            if stays {
                let code = await KeysOpen.run(opening: service.id, home: home, secrets: environment, directory: directory, screen: screen)
                if code != 0 { throw ExitCode(code) }
                return
            }
            let around = KeyUsers.Around.live(home: home, configDirectory: environment.configDirectory)
            let page = input(service, mine, state, around: around, endings: gate == .open, now: now)
            for line in KeyPage.lines(page, ink: screen.ink, width: screen.width, now: now) { steps.row(line) }
        case .permit(let typed):
            let code = await permit(typed, service: service, mine: mine, environment: environment, ctx: ctx, ink: screen.ink)
            if code != 0 { throw ExitCode(code) }
        case .live(let on):
            let code = await live(
                on, service: service, mine: mine, directory: directory, home: homeURL, environment: environment, screen: screen,
                owner: KeyOwnerSteps.live(environment: CLIProcess.environment()))
            if code != 0 { throw ExitCode(code) }
        }
    }

    /// `rv keys stripe allow refunds`: the rule in words, on the key agents
    /// use, after the owner's yes.
    private static func permit(
        _ typed: String, service: KeyService, mine: [SecretDefinition], environment: SecretsEnvironment, ctx: CommandContext,
        ink: Ink
    ) async -> Int32 {
        guard let rule = KeyReach.rule(service, typed: typed) else {
            let known = (KeyReach.actions[service.id] ?? []).map(\.word)
            let try_ = known.isEmpty ? "say it as \"POST /v1/…\"" : "try " + known.joined(separator: ", ")
            CommandContext.writeStderr(ink.error("rv doesn't know \(KeysBoard.field(typed)) for \(service.title): \(try_)", commands: []))
            return 1
        }
        let target = mine.first { KeyPair.isLive($0.name) == false && KeyReach.rules($0.delivery) != nil } ?? mine[0]
        return await SecretsEditRun.run(
            name: target.name, allow: [rule], remove: [], secrets: environment, owner: .live(environment: CLIProcess.environment()))
    }

    /// `rv keys stripe live`, in a project: agents there get the live key,
    /// once the owner says so. `rv keys stripe test` takes it back. Both go
    /// in the audit log (`keys.live`); live without the owner's yes is
    /// refused at the write.
    static func live(
        _ on: Bool, service: KeyService, mine: [SecretDefinition], directory: URL, home: URL,
        environment: SecretsEnvironment, screen: ProtectScreen, owner: KeyOwnerSteps
    ) async -> Int32 {
        let ink = screen.ink
        func refuse(_ text: String, _ commands: [String] = []) -> Int32 {
            CommandContext.writeStderr(ink.error(text, commands: commands))
            return 1
        }
        guard case .found(let project) = ProjectKeys.find(from: directory, home: home) else {
            return refuse("Say this inside the project it is for: rv finds no \(ProjectKeys.fileName) here")
        }
        guard let key = mine.first(where: { KeyPair.isLive($0.name) }) else {
            return refuse("rv keeps no live \(service.title) key", ["rv keys add \(service.id)"])
        }
        let base = KeyPair.base(key.name)
        let authority: ChangeAuthority
        if on {
            if let refusal = KeyOwnerGate.refusal(owner.gate, command: "rv keys \(service.id) live") {
                CommandContext.writeStderr(refusal)
                return OwnerConfirmation.refusalExitCode
            }
            guard case .approved(let approval) = await owner.approve(
                question: "  Let agents in \(KeysBoard.field(project.name)) use your live \(service.title) key? ⏎ ",
                summary: "let agents in \(project.name) use your live \(service.title) key")
            else {
                CommandContext.writeStdout(KeyOwnerGate.nothingChanged)
                return OwnerConfirmation.refusalExitCode
            }
            authority = .owner(approval)
        } else {
            authority = .tightening("live key taken back")
        }
        do throws(KeyProjects.LiveWriteError) {
            try KeyProjects.setLive(on, key: base, in: project.root.path, environment.configDirectory, by: authority)
        } catch {
            switch error {
            case .unrecorded(let unrecorded):
                CommandContext.writeStderr(ConfigChangeRefusal.message(command: "keys", unrecorded))
                return ConfigChangeRefusal.exitCode(unrecorded.reason)
            case .unreadable, .unwritable:
                return refuse("rv couldn't save that, so nothing changed", ["rv doctor"])
            }
        }
        var steps = screen.steps()
        let where_ = KeysBoard.field(project.name)
        steps.line("  \(ink.done) Agents in \(where_) use your \(on ? "live" : "test") \(service.title) key  \(ink.detail("from their next run"))")
        if on { steps.line("  " + MCPGlance.hint("rv keys \(service.id) test", "take it back", ink)) }
        return 0
    }
}
