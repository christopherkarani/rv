import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVMCP
import RVPolicy
import RVSecrets
import RVTheme

/// `rv mcp fix`: whatever keeps this Mac's MCP servers from working, put
/// right behind one Touch ID. App entries that point at rv for a server rv
/// no longer has get their original setup back (`MCPRepair`), an mcp.json
/// edited outside rv is trusted again once the person says so, a run-out
/// sign-in is signed in again, and then every server is asked for its
/// tools, so what the last line says is something rv saw.
enum MCPFixRun {
    struct Request: Sendable {
        /// `rv mcp fix linear`: this one alone.
        var server: String?
        var project: URL?
        /// The rv the apps launch.
        var rvPath: String
        /// The rv that counts as already running an entry.
        var rvExecutable: String
        var preview = false
    }

    /// What the person at the terminal answers, and what rv runs to check;
    /// a test hands in its own.
    struct Seams: Sendable {
        /// `question`, `answers` → the index taken; the last is always no.
        var ask: @Sendable (InkChoice) -> Int
        var check: @Sendable ([MCPServerDefinition]) async -> [String: MCPAnswer]
        /// Signs in to one remote server in the browser.
        var signIn: @Sendable (String) async -> Result<Void, CommandFailure>
        var reading = MCPRepair.Reading.live
        /// Whether rv holds a sign-in for a server.
        var holdsSignIn: @Sendable (String) -> Bool = { _ in false }
        /// Keeps what each server answered, for the next `rv mcp`.
        var note: @Sendable ([String: MCPServerHealth]) -> Void = { _ in }
    }

    /// Returns false when something still needs the person.
    static func run(
        _ request: Request, environment: MCPEnvironment, steps: inout InkSteps, width: Int, seams: Seams
    ) async -> Result<Bool, CommandFailure> {
        let ink = steps.ink
        // Owner-only: an agent's shell gets the refusal, never a prompt.
        if request.preview == false, environment.hasTerminal() == false {
            return .failure(MCPRun.needsTerminal("fix", "nothing changed"))
        }
        let base: MCPRun.MCPStoredConfiguration
        switch MCPRun.readSnapshot(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): base = loaded
        }
        let secrets: SecretsConfiguration
        switch SecretsConfiguration.load(configDirectory: environment.configDirectory) {
        case .failure(let error): return .failure(CommandFailure(error.message))
        case .success(let loaded): secrets = loaded
        }
        let keptKeys = Set(secrets.secrets.map(\.name))
        let inventory = MCPInventory.discover(
            home: environment.home, project: request.project, environment: environment.processEnvironment)
        let files = MCPHostFile.all(home: environment.home, project: request.project, environment: environment.processEnvironment)
        var plan = MCPRepair.plan(
            entries: inventory.entries, configuration: base.configuration, rvExecutable: request.rvExecutable, files: files,
            backupDirectory: URL(fileURLWithPath: MCPHostSetup.backupDirectory(environment.configDirectory), isDirectory: true),
            reading: seams.reading)
        var checked = base.configuration.servers
        if let word = request.server {
            if let server = checked.first(where: { $0.name.lowercased() == word.lowercased() }) {
                checked = [server]
                plan = MCPRepair.Plan()
            } else if plan.servers.contains(word) == false, plan.lost.contains(where: { $0.name == word }) == false {
                return .failure(MCPRemoveServerRun.unknown(word, ink: ink))
            }
        }
        let integrity = MCPIntegrity.status(
            of: base.bytes, configDirectory: environment.configDirectory, signing: environment.approvalSigning)
        let paused = integrity.isTrusted == false && base.configuration.servers.isEmpty == false

        steps.margin = "  "
        let wrong = plan.broken + (paused ? base.configuration.servers.count : 0)
        let servers = base.configuration.servers.count
        // One named server needs no count over it: its own lines say it all.
        if request.server == nil || wrong > 0 {
            steps.line(ink.header(
                "mcp fix", state: wrong > 0 ? .watching : .on,
                right: wrong > 0 ? MCPFixText.count(wrong) : "\(servers) server\(servers == 1 ? "" : "s")", width: width))
        }
        steps.line()
        guard wrong > 0 || servers > 0 else {
            steps.line("  Nothing to fix: rv has no MCP servers yet.")
            steps.line()
            steps.line("  " + ink.hint("Add one:", command: "rv mcp add"))
            return .success(true)
        }

        if paused {
            switch await trust(base, environment: environment, preview: request.preview, seams: seams, steps: &steps, width: width) {
            case .failure(let failure): return .failure(failure)
            case .success(false): return .success(false)
            case .success(true): break
            }
        }

        if plan.isEmpty == false {
            switch await restore(
                plan, request: request, base: base, secrets: secrets, keptKeys: keptKeys, inventory: inventory, files: files,
                environment: environment, seams: seams, steps: &steps, width: width)
            {
            case .failure(let failure): return .failure(failure)
            case .success(nil): return .success(false)
            case .success(let restored?):
                // Only what this run put back is asked; the rest worked before.
                if restored.isEmpty == false { checked = restored }
            }
        }
        if request.preview { return .success(wrong == 0) }
        guard checked.isEmpty == false else { return .success(plan.lost.isEmpty) }
        let good = await answer(checked, plan: plan, seams: seams, steps: &steps)
        if good, request.server != nil {
            steps.line()
            steps.line("  \(ink.hintMark) \(ink.command("rv mcp"))")
        }
        return .success(good)
    }

    // MARK: mcp.json edited outside rv

    private static func trust(
        _ base: MCPRun.MCPStoredConfiguration, environment: MCPEnvironment, preview: Bool, seams: Seams,
        steps: inout InkSteps, width: Int
    ) async -> Result<Bool, CommandFailure> {
        let ink = steps.ink
        let names = base.configuration.servers.map(\.name)
        steps.line("  \(ink.warn(MCPFixText.triangle)) rv's server list was changed outside rv, so all \(names.count) wait")
        for line in MCPFixText.nameLines(names, ink: ink, width: width) { steps.row(line) }
        steps.line()
        if preview { return .success(true) }
        while true {
            switch seams.ask(InkChoice(ink: ink, question: "Use the list as it is now?", answers: ["Yes", "show each", "no"])) {
            case 0:
                steps.begin("Waiting for Touch ID")
                switch await MCPRun.trust(environment: environment, show: { _ in }) {
                case .failure(let failure):
                    steps.finish { _ in .stopped("Not approved. Nothing changed.") }
                    return .failure(failure)
                case .success:
                    steps.finish { _ in .done("Touch ID") }
                    return .success(true)
                }
            case 1:
                for server in base.configuration.servers {
                    steps.row("  " + ink.name(MCPDisplayedText.field(server.name)))
                    for line in Ink.wrapped(MCPDisplayedText.field(MCPAdoption.shown(server)), width: max(20, width - 6), maxLines: 2) {
                        steps.row("    " + ink.detail(line))
                    }
                }
                steps.line()
            default:
                steps.line("  " + ink.detail("Nothing changed."))
                return .success(false)
            }
        }
    }

    // MARK: Entries for a server rv no longer has

    /// The servers put back, or nil when the person said no.
    private static func restore(
        _ plan: MCPRepair.Plan, request: Request, base: MCPRun.MCPStoredConfiguration, secrets: SecretsConfiguration,
        keptKeys: Set<String>, inventory: MCPInventory, files: [MCPHostFile], environment: MCPEnvironment, seams: Seams,
        steps: inout InkSteps, width: Int
    ) async -> Result<[MCPServerDefinition]?, CommandFailure> {
        let ink = steps.ink
        let copies = MCPFixText.foundCopies(plan)
        steps.begin("Looking for their original setups")
        if copies.count > 0 {
            steps.finish { _ in .done("Found \(copies.count) original setup\(copies.count == 1 ? "" : "s")") }
            for line in MCPFixText.nameLines(copies.names, ink: ink, width: width) { steps.row(line) }
        } else {
            steps.finish { _ in .none }
        }
        for line in MCPFixText.standardLines(plan, keptKeys: keptKeys, ink: ink, width: width) { steps.row(line) }
        for line in MCPFixText.lostLines(plan.lost, ink: ink) { steps.row(line) }
        guard plan.found.isEmpty == false else { return .success([]) }

        let planned: MCPAdoptionPlan
        switch adoption(plan, request: request, base: base, secrets: secrets, keptKeys: keptKeys, inventory: inventory, files: files) {
        case .failure(let error):
            return .failure(CommandFailure("\(CommandVocabulary.Glyph.stopped.rawValue) \(error.message); nothing changed"))
        case .success(let made): planned = made
        }
        steps.line()
        let changes = planned.preview.changes
        if request.preview {
            steps.line("  " + ink.detail("Nothing changed yet."))
            steps.line()
            steps.line("  " + ink.hint("Put them back:", command: "rv mcp fix"))
            return .success([])
        }
        let one = plan.found.count == 1
        asking: while true {
            switch seams.ask(InkChoice(
                ink: ink, question: "Put \(one ? "it" : "them") back for every agent?", answers: ["Yes", "show each", "no"]))
            {
            case 0: break asking
            case 1:
                for line in MCPFixText.each(plan, home: environment.home, ink: ink, width: width) { steps.row(line) }
                steps.line()
            default:
                steps.line("  " + ink.detail("Nothing changed."))
                return .success(nil)
            }
        }
        steps.begin("Waiting for Touch ID")
        let rewrites = MCPAdoptText.diff(changes, relaid: planned.preview.relaid, home: environment.home)
        let again = "rv mcp fix"
        if case .failure(let failure) = await MCPAdoptRun.confirmAndImport(
            planned.survey, base: base, secrets: secrets, rewrites: rewrites,
            unchanged: {
                planned.preview.changedPath().map {
                    CommandFailure(MCPAdoptRun.changedSinceConfirmed($0, again: again, home: environment.home))
                }
            },
            environment: environment,
            keepReview: { MCPAdoptRun.keep(review: $0, survey: planned.survey, environment: environment) }, show: { _ in })
        {
            steps.finish { _ in .stopped("Not approved. Nothing changed.") }
            return .failure(failure)
        }
        if case .failure(let error) = MCPAdoption.route(
            planned.preview.givingBack(plan.found), configDirectory: environment.configDirectory)
        {
            steps.finish { _ in .done("Touch ID") }
            if case .changed(let path) = error {
                return .failure(CommandFailure(MCPAdoptRun.changedAfterImport(
                    path, planned.survey.imports, again: again, home: environment.home)))
            }
            return .failure(CommandFailure("\(CommandVocabulary.Glyph.stopped.rawValue) \(error.message)"))
        }
        steps.finish { _ in .done("Touch ID") }
        for line in MCPAdoptText.manualLines(planned.preview.manualSteps) { steps.row("  " + line) }
        let names = Set(plan.servers)
        return .success((base.configuration.servers + planned.survey.imports.servers).filter { names.contains($0.name) })
    }

    /// `MCPAdoption.plan` over the apps' lists as they were before the
    /// entries broke, with every restored tool allowed and what rv's
    /// checked list knows (sites, kept key) filled in.
    static func adoption(
        _ plan: MCPRepair.Plan, request: Request, base: MCPRun.MCPStoredConfiguration, secrets: SecretsConfiguration,
        keptKeys: Set<String>, inventory: MCPInventory, files: [MCPHostFile]
    ) -> Result<MCPAdoptionPlan, MCPSetupError> {
        var originals: [String: MCPHostEntry] = [:]
        var merged = Set<String>()
        for found in plan.found {
            let key = found.entry.configPath + "\0" + found.entry.name
            // The second name of a server is not a second server.
            if found.server == found.entry.name { originals[key] = found.entry } else { merged.insert(found.entry.name) }
        }
        let entries = inventory.entries.compactMap { entry -> MCPHostEntry? in
            let key = entry.configPath + "\0" + entry.name
            if let original = originals[key] { return original }
            return plan.found.contains { $0.entry.configPath == entry.configPath && $0.entry.name == entry.name } ? nil : entry
        }
        return MCPAdoption.plan(
            entries: entries, configuration: base.configuration, secrets: secrets, rvExecutable: request.rvExecutable,
            servers: Set(plan.servers), files: files, rvPath: request.rvPath,
            choices: MCPAdoptionChoices(retired: merged), oneEntry: true
        ).map { planned in
            var planned = planned
            planned.survey.imports = BoxMCPPickup.allowingTools(planned.survey.imports)
            for index in planned.survey.imports.servers.indices {
                let server = planned.survey.imports.servers[index]
                let standard = plan.found.contains { found in
                    if case .standard = found.origin { return found.server == server.name }
                    return false
                }
                guard standard, let known = MCPKnownServers.find(server.name) else { continue }
                planned.survey.imports.servers[index] = known.completing(server, keptKeys: keptKeys)
            }
            return planned
        }
    }

    // MARK: Does it work

    private static func answer(
        _ servers: [MCPServerDefinition], plan: MCPRepair.Plan, seams: Seams, steps: inout InkSteps
    ) async -> Bool {
        let ink = steps.ink
        let count = servers.count
        steps.begin(count == 1 ? "Asking \(MCPDisplayedText.field(servers[0].name)) for its tools" : "Asking \(count) servers for their tools")
        var answers = await seams.check(servers)
        // A sign-in that ran out is signed in again here, one browser page
        // each, then that server is asked once more.
        let signIns = servers.filter { answers[$0.name] == .needsSignIn }
        if signIns.isEmpty == false {
            steps.abandon()
            var signed: [MCPServerDefinition] = []
            for server in signIns {
                let name = MCPAddServerRun.title(server.name)
                steps.begin("Sign in to \(name) in your browser")
                switch await seams.signIn(server.name) {
                case .success:
                    signed.append(server)
                    steps.finish { .done("Signed in to \(name), in your browser", detail: Ink.worthTiming($0)) }
                case .failure(let failure):
                    steps.finish { _ in .watched("\(name) is still signed out") }
                    // What it needs from the person beyond another try.
                    if case .needsClientID? = failure.signIn?.cause, let command = failure.signIn?.commands.first {
                        steps.line("    \(ink.hintMark) \(ink.command(command))")
                    }
                    for line in failure.signIn?.detail ?? [] { steps.line("    " + ink.detail(CLIErrorLine.sentence(line))) }
                }
            }
            steps.begin("Asking \(count == 1 ? "it" : "them") again")
            for (name, answer) in await seams.check(signed) { answers[name] = answer }
        }
        seams.note(answers.mapValues(\.health))
        let good = answers.values.contains(where: \.isAnswering)
        steps.finish { _ in
            let line = MCPFixText.answered(answers, merged: plan.merged, ink: ink)
            return good ? .done(line) : .watched(line)
        }
        for server in servers {
            guard let answer = answers[server.name] else { continue }
            for line in MCPFixText.problem(server.name, answer, signedInBefore: seams.holdsSignIn(server.name), ink: ink) { steps.line(line) }
        }
        return answers.values.allSatisfy(\.isAnswering) && plan.lost.isEmpty
    }
}

struct MCPFix: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "fix",
        abstract: "Put right the MCP servers that can't start, then check that each one answers.")

    @Argument(help: "One server. Default: every one that needs it.") var server: String?
    @Option(help: "Project directory for project-scoped configs. Default: current directory.") var project: String?
    @Option(help: ArgumentHelp("rv path the apps should launch. Default: this rv.", visibility: .hidden)) var rvPath: String?
    @Flag(help: "Show what rv would put back; change nothing.") var preview = false
    @OptionGroup var format: FormatFlags

    func run() async throws {
        let ctx = CommandContext.current(command: "mcp fix", format: format)
        let home = try ctx.requireHome()
        let environment = MCPEnvironment.live(home: home)
        let screen = ProtectScreen(ctx: ctx)
        var steps = screen.steps()
        let request = MCPFixRun.Request(
            server: server, project: MCPRun.projectURL(project),
            rvPath: rvPath ?? MCPRun.rvExecutablePath(environment: environment.processEnvironment),
            rvExecutable: MCPExecutable.currentPath(), preview: preview)
        let check = MCPAnswerCheck(executable: request.rvExecutable)
        let seams = MCPFixRun.Seams(
            ask: { $0.ask() }, check: { await check.run($0) },
            signIn: { name in await MCPFixRun.signIn(name, environment: environment, home: home) },
            holdsSignIn: environment.oauthTokens.holds,
            note: { MCPHealthFile(configDirectory: environment.configDirectory).note($0) })
        switch await MCPFixRun.run(request, environment: environment, steps: &steps, width: screen.width, seams: seams) {
        case .failure(let failure):
            try ctx.fail(MCPAdoptRun.paint(failure.message + "\n", fd: STDERR_FILENO), exitCode: failure.exitCode)
        case .success(let fixed):
            if fixed == false, preview == false { throw ExitCode(1) }
        }
    }
}

extension MCPFixRun {
    /// `rv mcp connect` for one server, saying nothing itself.
    static func signIn(_ name: String, environment: MCPEnvironment, home: HomeDirectory) async -> Result<Void, CommandFailure> {
        await withCheckedContinuation { done in
            // The flow waits on the browser, so off the cooperative pool.
            Thread.detachNewThread {
                let result = MCPRun.connect(
                    server: name, clientID: nil, scope: nil, forget: false, resolver: .live(home: home.rawValue),
                    flow: MCPOAuthFlow(present: { MCPConnect.open($0) }), environment: environment)
                done.resume(returning: result.map { _ in })
            }
        }
    }
}
