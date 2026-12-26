import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVMCP
import RVPolicy
import RVSecrets
import RVTheme

/// `rv keys find`: look for keys in plain files and offer to keep them.
/// `--clean` then takes the values out of those files.
struct KeysFind: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "find", abstract: "Look for keys in projects, shell files and app settings, and keep them.")

    @Flag(name: .long, help: "Take the values of keys rv keeps out of those files. `rv undo` puts them back.")
    var clean = false

    func run() async throws {
        let ctx = CommandContext.current(command: "keys find", json: false, robot: false, plain: false, noColor: false)
        let home = try ctx.requireHome()
        let typed = clean ? "rv keys find --clean" : "rv keys find"
        let gate = KeysGate.decide(
            interactive: KeysTerminal.current().isInteractive(),
            agents: AgentHostMarkers.callingHosts(in: CLIProcess.environment()))
        if let refusal = KeyOwnerGate.refusal(gate, command: typed) {
            CommandContext.writeStderr(refusal)
            throw ExitCode(OwnerConfirmation.refusalExitCode)
        }
        let code = KeyFindRun.live(clean: clean, home: home, ctx: ctx)
        if code != 0 { throw ExitCode(code) }
    }
}

enum KeyFindRun {
    struct Seams {
        var scan: () -> KeyFind.Scan
        var ask: (InkChoice) -> Int
    }

    static func live(clean: Bool, home: HomeDirectory, ctx: CommandContext) -> Int32 {
        let secrets = SecretsEnvironment.live(home: home)
        let homeURL = URL(fileURLWithPath: home.rawValue, isDirectory: true)
        let here = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let environment = CLIProcess.environment()
        let screen = ProtectScreen(ctx: ctx)
        var steps = screen.steps()
        return run(
            clean: clean, secrets: secrets, steps: &steps, width: screen.width,
            seams: Seams(
                scan: {
                    let seen = KeyProjects.load(secrets.configDirectory).map { Array($0.projects.keys) } ?? []
                    let (roots, partial) = KeyFind.projects(home: homeURL, here: here, seen: seen)
                    return KeyFind.scan(
                        home: homeURL, roots: roots, partial: partial,
                        shellFiles: KeyScanSources.shellFiles(home: homeURL, environment: environment),
                        entries: MCPInventory.discover(home: homeURL, project: nil, environment: environment).entries)
                },
                ask: { $0.ask() }))
    }

    static func run(clean: Bool, secrets: SecretsEnvironment, steps: inout InkSteps, width: Int, seams: Seams) -> Int32 {
        let ink = steps.ink
        let configuration: SecretsConfiguration
        switch SecretsRun.configuration(secrets) {
        case .failure(let failure):
            steps.line("  \(ink.stopped) \(failure.message)")
            return 1
        case .success(let loaded): configuration = loaded
        }
        steps.margin = "  "
        steps.begin("Looking")
        let scan = seams.scan()
        let values = keptValues(configuration, secrets: secrets, names: Set(scan.sightings.map(\.name)))
        let plan = KeyFind.plan(scan, kept: configuration.secrets, values: values)
        steps.abandon()
        if clean { return empty(plan, values: values, secrets: secrets, steps: &steps, seams: seams) }
        for line in KeyFind.lines(plan, scan: scan, ink: ink, width: width) { steps.row(line) }
        guard plan.offers.isEmpty == false else {
            for line in KeyFind.leftHint(plan.kept, ink: ink) { steps.line(line) }
            return 0
        }
        steps.line()
        guard let picked = pick(plan.offers, ink: ink, ask: seams.ask) else {
            steps.line("  " + ink.detail("Nothing changed."))
            return 0
        }
        steps.begin("Keeping \(picked.count == 1 ? "it" : "them")")
        var failed: [(String, String)] = []
        for offer in picked {
            let stored = SecretsRun.set(
                name: offer.target.name, value: offer.value.bytes, definition: offer.target.definition, agents: offer.target.agents,
                description: "kept by rv keys find", environment: secrets, by: .unasked(.keyCommand))
            if case .failure(let failure) = stored { failed.append((offer.title, failure.message)) }
        }
        let kept = picked.count - failed.count
        steps.finish { _ in
            kept > 0 ? .done("\(kept) kept", detail: " your files are unchanged and still work") : .stopped("Nothing kept")
        }
        for (title, why) in failed { steps.line("  \(ink.stopped) \(KeysBoard.field(title)) not kept: \(why)") }
        if kept > 0 { for line in KeyFind.leftHint(plan.offers.isEmpty ? [] : scan.sightings, ink: ink) { steps.line(line) } }
        return failed.isEmpty ? 0 : 1
    }

    /// `Keep all 9?  Yes  let me pick · no`. Nil for no.
    static func pick(_ offers: [KeyFind.Offer], ink: Ink, ask: (InkChoice) -> Int) -> [KeyFind.Offer]? {
        if offers.count == 1 {
            return ask(InkChoice(ink: ink, question: "Keep it?", answers: ["Yes", "no"])) == 0 ? offers : nil
        }
        switch ask(InkChoice(ink: ink, question: "Keep all \(offers.count)?", answers: ["Yes", "let me pick", "no"])) {
        case 0: return offers
        case 1:
            let chosen = offers.filter { offer in
                let where_ = offer.places.first.map(KeyFind.shown) ?? ""
                return ask(InkChoice(ink: ink, question: "\(KeysBoard.field(offer.title))  \(ink.detail(where_))", answers: ["Keep", "skip"])) == 0
            }
            return chosen.isEmpty ? nil : chosen
        default: return nil
        }
    }

    /// What rv keeps now, for the names a file also has and their live twins.
    static func keptValues(_ configuration: SecretsConfiguration, secrets: SecretsEnvironment, names: Set<String>) -> [String: Data] {
        let services = Set(names.map { KeyBook.service(named: $0).id })
        var values: [String: Data] = [:]
        for definition in configuration.secrets where services.contains(KeyBook.service(named: definition.name).id) {
            guard case .keychain = definition.source, let value = read(definition, secrets) else { continue }
            values[definition.name] = Data(value.revealed())
        }
        return values
    }

    private static func read(_ definition: SecretDefinition, _ secrets: SecretsEnvironment) -> SecretValue? {
        try? SecretRelease(resolver: secrets.resolver, managed: secrets.managed, now: secrets.now)
            .readSource(definition.source, named: definition.name).get()
    }

    private static func empty(
        _ plan: KeyFind.Plan, values: [String: Data], secrets: SecretsEnvironment, steps: inout InkSteps, seams: Seams
    ) -> Int32 {
        let ink = steps.ink
        let mine = plan.kept.filter { if case .app = $0.place { false } else { true } }
        let apps = MCPFixText.unique(plan.kept.compactMap { if case .app(let app) = $0.place { app } else { nil } })
        func appLines() {
            for app in apps {
                steps.line("  " + MCPGlance.hint("rv mcp add", "moves \(KeysBoard.field(MCPAddServerText.possessive(app))) servers and their keys into rv", ink))
            }
        }
        steps.line()
        guard mine.isEmpty == false else {
            steps.line("  \(ink.done) No kept key is in a file rv can empty")
            if plan.offers.isEmpty == false { steps.line("  " + MCPGlance.hint("rv keys find", "\(plan.offers.count) not kept yet", ink)) }
            appLines()
            return 0
        }
        let places = MCPFixText.unique(mine.map { KeyFind.shown($0.place) })
        for place in places { steps.line("    " + place) }
        steps.line()
        let question = "Take \(mine.count) kept value\(mine.count == 1 ? "" : "s") out of \(places.count == 1 ? "that file" : "those \(places.count) files")?"
        guard seams.ask(InkChoice(ink: ink, question: question, answers: ["Yes", "no"])) == 0 else {
            steps.line("  " + ink.detail("Nothing changed."))
            return 0
        }
        steps.begin("Emptying them")
        let (run, failed) = KeyClean.clean(
            mine, keptAs: { sighting in values.first { $0.value == sighting.value.bytes }?.key },
            configDirectory: secrets.configDirectory, now: secrets.now())
        steps.finish { _ in
            run.count > 0
                ? .done("\(run.count) value\(run.count == 1 ? "" : "s") out", detail: " apps get them from rv run") : .stopped("Nothing changed")
        }
        for path in failed { steps.line("  \(ink.stopped) \(KeysBoard.field(URL(fileURLWithPath: path).lastPathComponent)) couldn't be changed, so it is as it was") }
        if run.count > 0 {
            steps.line()
            steps.line("  " + MCPGlance.hint("rv run npm run dev", "start your app with them", ink))
            steps.line("  " + MCPGlance.hint("rv undo", "puts them back", ink))
        }
        appLines()
        return failed.isEmpty ? 0 : 1
    }

    // MARK: rv undo

    /// The newest `--clean`, when nothing rv kept a copy of is newer.
    static func latestClean(_ configDirectory: URL, newerThan copy: Date?) -> KeyClean.Run? {
        guard let run = KeyClean.runs(configDirectory).last else { return nil }
        if let copy, copy > run.time { return nil }
        return run
    }

    static func undo(_ run: KeyClean.Run, secrets: SecretsEnvironment, home: String, ink: Ink, ask: (InkChoice) -> Int) -> (lines: [String], code: Int32) {
        let homeURL = URL(fileURLWithPath: home, isDirectory: true)
        let files = run.files.map { KeysBoard.field(KeyScanSources.displayPath(URL(fileURLWithPath: $0.path), home: homeURL)) }
        let question = "Put \(run.count) key\(run.count == 1 ? "" : "s") back in \(files.count == 1 ? files[0] : "\(files.count) files")?"
        guard ask(InkChoice(ink: ink, question: question, answers: ["Yes", "no"])) == 0 else { return (["  " + ink.detail("Nothing changed.")], 0) }
        let configuration = try? SecretsRun.configuration(secrets).get()
        let (back, count, left) = KeyClean.undo(run, configDirectory: secrets.configDirectory) { name in
            configuration?.secret(named: name).flatMap { read($0, secrets) }.map { String(decoding: $0.revealed(), as: UTF8.self) }
        }
        var lines: [String] = []
        if back > 0 { lines.append("  \(ink.done) \(back) back in \(count) file\(count == 1 ? "" : "s")") }
        if left > 0 { lines.append("  \(ink.warn(KeysBoard.triangle)) \(left) left out: the line changed since, or rv no longer keeps the key") }
        return (lines, back > 0 ? 0 : 1)
    }
}
