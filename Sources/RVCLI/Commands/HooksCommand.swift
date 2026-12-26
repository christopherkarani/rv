import ArgumentParser
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVPresentation
import RVTheme

/// What `rv hooks …` asks for, read from its words.
enum HooksRequest: Equatable {
    case board
    case page(HookHost)
    case set(HookSetting, HookHost, lasting: TimeInterval?)
    case all(HookSetting, lasting: TimeInterval?)
    /// `rv hooks off`: which agent?
    case pick(HookSetting, lasting: TimeInterval?)
    case fix

    struct Refusal: Error, Equatable {
        var what: String
        var commands: [String]
    }

    static let everyone = "all"
    static let fixWord = "fix"

    /// `claude`, or a name people use for it.
    static func host(_ word: String) -> HookHost? {
        let word = word.lowercased()
        return switch word {
        case "claude-code": .claude
        case "agy": .antigravity
        default: HookHost(rawValue: word)
        }
    }

    static func parse(_ words: [String]) -> Result<HooksRequest, Refusal> {
        let command = HooksBoard.command
        guard let first = words.first?.lowercased() else { return .success(.board) }
        let rest = Array(words.dropFirst())
        if first == fixWord, rest.isEmpty { return .success(.fix) }
        if let setting = HookSetting(rawValue: first) {
            return length(rest, setting).map { .pick(setting, lasting: $0) }
        }
        let host = host(first)
        guard host != nil || first == everyone else {
            return .failure(Refusal(what: "rv doesn't know an agent called \(DisplayedText.field(words[0]))", commands: [command]))
        }
        guard let word = rest.first else {
            return .success(host.map(HooksRequest.page) ?? .board)
        }
        guard let setting = HookSetting(rawValue: word.lowercased()) else {
            return .failure(Refusal(
                what: "An agent can be on, watch or off", commands: HookSetting.allCases.map { "\(command) \(first) \($0.rawValue)" }))
        }
        return length(Array(rest.dropFirst()), setting).map { seconds in
            host.map { .set(setting, $0, lasting: seconds) } ?? .all(setting, lasting: seconds)
        }
    }

    private static func length(_ words: [String], _ setting: HookSetting) -> Result<TimeInterval?, Refusal> {
        guard let word = words.first else { return .success(nil) }
        let example = "\(HooksBoard.command) codex watch 30m"
        guard setting == .watch else { return .failure(Refusal(what: "Only watch takes a time", commands: [example])) }
        guard words.count == 1, let seconds = PauseRun.duration(word) else {
            return .failure(Refusal(what: "Watch for 1 minute to 1 hour", commands: [example]))
        }
        return .success(seconds)
    }
}

/// `rv hooks`: every agent, its hook, and whether rv stops or only watches.
struct HooksCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: CommandVocabulary.Command.hooks.rawValue,
        abstract: "See each agent's hook, and turn stopping on or off for one."
    )

    @Argument(help: ArgumentHelp(
        "An agent, all or fix; then on, watch or off; watch takes a time such as 30m.", valueName: "agent"))
    var words: [String] = []

    @OptionGroup
    var format: FormatFlags

    func run() async throws {
        guard let env = SetupEnvironment.live() else {
            try CommandContext.failHomeMissing(command: HooksBoard.word)
        }
        let json = format.json || format.robot
        let (appearance, animate) = CeremonyCLI.appearance(
            json: json, robot: format.robot, plain: format.plain, noColor: format.noColor)
        let palette = json ? colorOffPalette : appearance.palette
        let ink = Ink(palette)
        let width = min(100, terminalColumns(isTerminal: CLIProcess.stdoutIsTTY()))
        let requester = HostModeRequester.live()
        let owner: HooksChange.OwnerCheck = { summary in
            #if canImport(LocalAuthentication)
            CommandContext.writeStderr("  Touch ID to \(summary) …\n")
            #endif
            return try await CLIOwnerAuth.requireAuthenticated(reason: "Authenticate to \(summary).")
        }

        switch HooksRequest.parse(words) {
        case .failure(let refusal):
            try CeremonyCLI.emit(HooksChange.refuse(refusal.what, commands: refusal.commands, exitCode: EX_USAGE))
        case .success(.board):
            try await show(nil, env: env, json: json, animate: animate, palette: palette, width: width)
        case .success(.page(let host)):
            try await show(host, env: env, json: json, animate: animate, palette: palette, width: width)
        case .success(.fix):
            try await fix(env: env, json: json, palette: palette, requester: requester)
        case .success(.set(let setting, let host, let seconds)):
            try CeremonyCLI.emit(await HooksChange.set(
                setting, for: host, lasting: seconds, env: env, requester: requester, json: json, ink: ink,
                width: width, authenticate: owner))
        case .success(.all(let setting, let seconds)):
            try CeremonyCLI.emit(await HooksChange.all(
                setting, lasting: seconds, env: env, requester: requester, json: json, ink: ink, width: width,
                authenticate: owner))
        case .success(.pick(let setting, let seconds)):
            guard let host = try pick(setting, env: env, ink: ink, json: json) else { return }
            try CeremonyCLI.emit(await HooksChange.set(
                setting, for: host, lasting: seconds, env: env, requester: requester, json: json, ink: ink,
                width: width, authenticate: owner))
        }
    }

    /// The board or one agent's page. A person at a terminal gets fresh
    /// proofs first; a pipe or an agent reads what is known.
    private func show(
        _ host: HookHost?, env: SetupEnvironment, json: Bool, animate: Bool, palette: Palette, width: Int
    ) async throws {
        let boxes = HooksRead.runningBoxes(home: env.home)
        if json { try CeremonyCLI.emit(HooksChange.document(env, only: host, now: Date(), boxes: boxes)) }
        let facts: HooksFacts
        do {
            if animate { await Self.prove(host, env: env, palette: palette) }
            facts = try HooksRead.facts(env, boxes: boxes)
        } catch {
            try CeremonyCLI.emit(HooksChange.refuse(
                "rv couldn't read the agents' hooks", commands: [CommandVocabulary.Command.doctor.invocation], exitCode: EX_SOFTWARE))
        }
        let screen = if let host, let agent = facts.agent(host) {
            HooksPage.screen(agent, facts, HooksRead.page(host, env: env, now: Date()), now: Date(), width: width)
        } else {
            HooksBoard.board(facts, now: Date())
        }
        CommandContext.writeStdout(screen.render(Ink(palette), width: width))
    }

    /// How old a proof may be before looking runs it again.
    static let proofAge: TimeInterval = 10 * 60

    private static func prove(_ host: HookHost?, env: SetupEnvironment, palette: Palette) async {
        let layout = OwnedPaths(home: env.home)
        guard let snapshot = try? SetupRun.inspectInstallations(layout: layout, env: env) else { return }
        let times = HookProofTimes(configDirectory: URL(fileURLWithPath: layout.configDirectory, isDirectory: true))
        let known = times.read()
        let old = HookHost.allCases.filter { candidate in
            guard host == nil || candidate == host, snapshot.state(for: candidate) == .wired else { return false }
            return known[candidate].map { Date().timeIntervalSince($0.at) > proofAge || $0.stopped == false } ?? true
        }
        guard old.isEmpty == false else { return }
        var steps = InkSteps.stdout(palette: palette)
        steps.begin("Testing each agent's hook")
        let results = await DoctorHookEntrypoints.prove(snapshot, paths: layout, fileManager: env.fileManager)
        times.record(results)
        steps.finish { _ in .none }
    }

    /// Which agent, for `rv hooks off`; nil when the person left.
    private func pick(_ setting: HookSetting, env: SetupEnvironment, ink: Ink, json: Bool) throws -> HookHost? {
        let example = "\(HooksBoard.command) claude \(setting.rawValue)"
        guard json == false, InkPicker.available(environment: CLIProcess.environment()),
              let facts = try? HooksRead.facts(env), facts.here.isEmpty == false
        else {
            try CeremonyCLI.emit(HooksChange.refuse("Which agent?", commands: [example], exitCode: EX_USAGE))
        }
        let agents = HooksBoard.ordered(facts)
        CommandContext.writeStdout(Screen([.header(HooksBoard.word, right: "turn which agent to \(setting.rawValue)?"), .gap]).render(ink))
        let picked = InkPicker(ink: ink).run(agents.map {
            InkPicker.Item(
                row: HooksBoard.pad($0.host.agentName, 15) + ink.detail(HooksBoard.stateWord(facts.state($0))),
                search: $0.host.agentName, preview: [])
        })
        return picked.map { agents[$0].host }
    }

    private func fix(env: SetupEnvironment, json: Bool, palette: Palette, requester: HostModeRequester) async throws {
        guard let facts = try? HooksRead.facts(env) else {
            try CeremonyCLI.emit(HooksChange.refuse(
                "rv couldn't read the agents' hooks", commands: [CommandVocabulary.Command.doctor.invocation], exitCode: EX_SOFTWARE))
        }
        let ink = Ink(palette)
        var steps = InkSteps.stdout(palette: palette)
        var failed = false
        if json == false { steps.line(ink.header(HooksBoard.word, right: HooksRequest.fixWord)); steps.line() }
        let agents = HooksBoard.ordered(facts).filter { facts.state($0).needsAHand }
        for agent in agents {
            let name = agent.host.agentName
            switch facts.state(agent) {
            case .gone, .broken:
                if json == false { steps.begin("Putting \(name)'s hook back") }
                let end = await HooksFix.repair(agent.host, env: env)
                if case .failed = end { failed = true }
                if json == false { steps.finish { _ in Self.words(end, name) } }
            case .taken where json == false:
                let path = OwnedPaths(home: env.home).hostAdapters.first { $0.host == agent.host }?.destination ?? ""
                steps.line("\(ink.mark(.watching)) \(name): \(HooksBoard.reason(agent, .taken))  \(ink.detail(DisplayedText.field(path)))")
                guard requester.atTerminal, HostAdapterInstallation.wholeProgramHosts.contains(agent.host) else { continue }
                CommandContext.writeStdout("  Put rv's hook there and keep the old file beside it? \(ink.detail("[y/N]")) ")
                guard ["y", "yes"].contains((readLine() ?? "").trimmingCharacters(in: .whitespaces).lowercased()) else { continue }
                steps.begin("Putting rv's hook in \(name)")
                let end = await HooksFix.repair(agent.host, env: env, replacing: true)
                if case .failed = end { failed = true }
                steps.finish { _ in Self.words(end, name) }
            case .needsYou where json == false:
                steps.line("\(ink.mark(.watching)) \(name): one step only \(name) can do")
                steps.line("  " + ink.detail(HooksBoard.step(agent.host) ?? ""))
            case .unproved where json == false:
                steps.line("\(ink.stopped) \(name)'s hook is there, but its last test stop failed")
                steps.line("  " + ink.detail("Find out why:") + " " + ink.command(CommandVocabulary.Command.doctor.invocation))
            default: break
            }
        }
        if json { CeremonyCLI.write(HooksChange.document(env, now: Date())) }
        else if agents.isEmpty { steps.verdict("\(ink.mark(.done)) Every hook is in place") }
        if failed { throw ExitCode(EX_SOFTWARE) }
    }

    private static func words(_ end: HooksFix.End, _ name: String) -> InkStepEnd {
        switch end {
        case .fixed(.proved): .done("\(name)'s hook is back", detail: "test stop passed")
        case .fixed(let outcome): .stopped("\(name)'s hook is back, but its test stop failed: \(DoctorProofWords.detail(outcome)). Run \(CommandVocabulary.Command.doctor.invocation)")
        case .failed(let why): .stopped("\(name): \(why)")
        }
    }
}
