#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import ArgumentParser
import Foundation
import RVDomain
import RVFileStore
import RVHistory
import RVIsolation
import RVMCP
import RVPolicy
import RVSecrets
import RVTheme
import Synchronization

/// `rv mcp add [<host>]`: find the MCP servers every agent host already
/// has, show what rv would take and what it would leave (one line each),
/// show the exact host config rewrites, then with one owner confirmation
/// import them (local servers sealed, credentials into rv keys by name)
/// and point the hosts at rv's gateway. `rv mcp remove` puts the host
/// entries back. Discovery only reads files: no server is started.
enum MCPAdoptRun {
    struct Request: Sendable {
        /// nil: every host.
        var hosts: Set<MCPHost>?
        /// The host word the person typed, for the next command.
        var typed: String?
        var servers: [String] = []
        var project: URL?
        var preview = false
        /// One row per server, and the file each app keeps, before confirming.
        var details = false
        /// Keep each app's own list, one rv entry per server, instead of
        /// one `rv` entry per app that serves every server.
        var keepLists = false
        /// The rv the hosts launch.
        var rvPath: String
        /// The rv that counts as already governing an entry.
        var rvExecutable: String
    }

    static func add(
        _ request: Request, environment: MCPEnvironment, show: @escaping @Sendable (String) -> Void,
        ask: @escaping @Sendable (MCPAdoptQuestion) -> Int? = { _ in nil },
        restarter: MCPAppRestarter = .none,
        confirmRestart: @escaping @Sendable () -> Bool = { false },
        clock: @escaping @Sendable () -> Date = Date.init
    ) async -> Result<String, CommandFailure> {
        let started = clock()
        let again = MCPAdoptText.command("add", typed: request.typed)
        // Owner-only: checked before anything is read, so an agent's shell
        // gets the refusal instead of a Touch ID prompt nobody asked for.
        if request.preview == false, environment.hasTerminal() == false {
            return .failure(MCPRun.needsTerminal(MCPAdoptText.words("add", typed: request.typed), "nothing changed"))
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
        let inventory = MCPInventory.discover(
            home: environment.home, project: request.project, environment: environment.processEnvironment)
        let files = MCPHostFile.all(home: environment.home, project: request.project, environment: environment.processEnvironment)
        func plan(_ choices: MCPAdoptionChoices) -> Result<MCPAdoptionPlan, CommandFailure> {
            MCPAdoption.plan(
                entries: inventory.entries, configuration: base.configuration, secrets: secrets,
                rvExecutable: request.rvExecutable, hosts: request.hosts,
                servers: request.servers.isEmpty ? nil : Set(request.servers), files: files, rvPath: request.rvPath,
                choices: choices, oneEntry: request.keepLists == false
            ).mapError { CommandFailure("\(CommandVocabulary.Glyph.stopped.rawValue) \($0.message); nothing changed") }
        }
        var planned: MCPAdoptionPlan
        switch plan(MCPAdoptionChoices()) {
        case .failure(let failure): return .failure(failure)
        case .success(let first): planned = first
        }
        let missing = request.servers.filter { name in planned.survey.rows.contains { $0.name == name } == false }
        guard missing.isEmpty else {
            let shown = missing.map(MCPDisplayedText.field).joined(separator: ", ")
            return .failure(CommandFailure("\(CommandVocabulary.Glyph.stopped.rawValue) no host has an MCP server named \(shown)"))
        }
        let asked = request.hosts.map { hosts in MCPHost.allCases.filter(hosts.contains) } ?? []
        let problems = inventory.problems.filter { problem in
            request.hosts == nil || files.contains { $0.path.path == problem.path && request.hosts?.contains($0.host) == true }
        }
        let heading = MCPAdoptText.summary(
            planned.survey, asked: asked, problems: problems, home: environment.home,
            took: request.preview ? nil : clock().timeIntervalSince(started), joining: planned.preview.joining)
        let questions = MCPAdoptQuestions.build(
            planned.survey, configuration: base.configuration, configDirectory: environment.configDirectory, home: environment.home)
        let total = { (survey: MCPAdoptionSurvey) in base.configuration.servers.count + survey.imports.servers.count }
        guard planned.survey.adopting > 0 || questions.isEmpty == false || planned.preview.changes.isEmpty == false else {
            let more = request.details ? details(planned, home: environment.home) : []
            let serving = planned.preview.serving
            let last = request.keepLists == false && serving.isEmpty == false
                ? MCPAdoptText.alreadyServing(apps: serving.count, servers: total(planned.survey))
                : MCPAdoptText.nothingToAdd(planned.survey)
            return .success((heading + more + [last]).joined(separator: "\n") + "\n")
        }
        if request.preview {
            let more = request.details
                ? details(planned, home: environment.home) + MCPAdoptText.diff(planned.preview.changes, relaid: planned.preview.relaid, home: environment.home)
                : []
            let next = ["  nothing changed yet", "\(CommandVocabulary.Glyph.next.rawValue) \(again)"]
            return .success((heading + more + next).joined(separator: "\n") + "\n")
        }
        show((heading + (request.details ? details(planned, home: environment.home) : [])).joined(separator: "\n") + "\n")
        // One question per conflict rv can fix, before the one confirmation.
        if questions.isEmpty == false {
            var picks: [MCPAdoptQuestions.Pick] = []
            for question in questions {
                if let index = ask(question), question.picks.indices.contains(index) { picks.append(question.picks[index]) }
            }
            let choices = MCPAdoptQuestions.choices(picks)
            if choices.isEmpty == false {
                switch plan(choices) {
                case .failure(let failure): return .failure(failure)
                case .success(let answered): planned = answered
                }
            }
        }
        let (survey, preview) = (planned.survey, planned.preview)
        guard survey.adopting > 0 || preview.changes.isEmpty == false else { return .success(MCPAdoptText.nothingToAdd(survey) + "\n") }
        let rewrites = MCPAdoptText.diff(preview.changes, relaid: preview.relaid, home: environment.home)
        let apps = MCPHost.allCases.filter { host in preview.changes.contains { $0.host == host } || preview.serving.contains(host) }
        if survey.imports.servers.isEmpty == false || rewrites.isEmpty == false {
            show(MCPAdoptText.confirmLine(survey, details: request.details, again: again, apps: apps.count) + "\n")
        }
        // The owner confirms these bytes: a host file that changes before
        // rv writes is not rewritten at all.
        let unchanged = { () -> CommandFailure? in
            preview.changedPath().map { CommandFailure(changedSinceConfirmed($0, again: again, home: environment.home)) }
        }
        let review = Mutex<String?>(nil)
        if case .failure(let failure) = await confirmAndImport(
            survey, base: base, secrets: secrets, rewrites: rewrites, unchanged: unchanged,
            environment: environment, keepReview: { text in review.withLock { $0 = text } }, show: show)
        {
            return .failure(failure)
        }
        let routed = route(
            survey, preview: preview, request: request, environment: environment,
            reach: (apps: apps.count, servers: total(survey)), took: { clock().timeIntervalSince(started) })
        guard case .success(let done) = routed else { return routed }
        if let text = review.withLock({ $0 }) { keep(review: text, survey: survey, environment: environment) }
        // Restart only the open apps rv changed, and only on ⏎.
        let changed = MCPHost.allCases.filter { host in preview.changes.contains { $0.host == host } }
        let open = restarter.running(changed)
        guard open.isEmpty == false else { return .success(done) }
        show(done)
        let names = MCPAdoptText.spelledList(open.map(\.displayName))
        show("  \(names) \(open.count == 1 ? "is" : "are") open · ⏎ restart \(open.count == 1 ? "it" : "them") · esc later\n")
        guard confirmRestart() else { return .success("  restart \(names) when you're ready\n") }
        let failed = restarter.restart(open)
        let back = open.filter { failed.contains($0) == false }
        var lines: [String] = []
        if back.isEmpty == false {
            lines.append("\(CommandVocabulary.Glyph.done.rawValue) \(MCPAdoptText.spelledList(back.map(\.displayName))) restarted")
        }
        if failed.isEmpty == false {
            lines.append("\(CommandVocabulary.Glyph.watched.rawValue) restart \(MCPAdoptText.spelledList(failed.map(\.displayName))) yourself")
        }
        return .success(lines.joined(separator: "\n") + "\n")
    }

    /// The per-server table for `--details`, with the file each app keeps.
    static func details(_ planned: MCPAdoptionPlan, home: URL) -> [String] {
        var files: [MCPHost: String] = [:]
        for change in planned.preview.changes where files[change.host] == nil { files[change.host] = change.path }
        return MCPAdoptText.details(planned.survey, changedFiles: files, home: home)
    }

    /// The whole review the owner confirmed (every server's command,
    /// policy, sandbox and every host rewrite), kept owner-only beside the
    /// backups, and named in the audit log with its digest.
    static func keep(review: String, survey: MCPAdoptionSurvey, environment: MCPEnvironment) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let file = URL(fileURLWithPath: MCPHostSetup.backupDirectory(environment.configDirectory))
            .appendingPathComponent("mcp-add-\(formatter.string(from: Date())).review.txt")
        try? FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let saved = OwnerOnlyFile.write(Data(review.utf8), to: file)
        let names = survey.rows.filter(\.isAdopted).map(\.name)
        var detail = [
            "servers": ConfigChangeAudit.list(Array(Set(names)).sorted()),
            "sha256": RVDigest.sha256Hex(Array(review.utf8)),
        ]
        if saved { detail["review"] = file.path }
        MCPRun.auditOrLog(
            AuditEvent(
                time: Date(), kind: .mcpApproval, decision: .allowed, subject: "mcp.add",
                reason: "owner confirmed rv mcp add", source: "rv mcp add", detail: detail),
            configDirectory: environment.configDirectory)
    }

    static func changedSinceConfirmed(_ path: String, again: String, home: URL) -> String {
        let shown = MCPDisplayedText.field(MCPReview.abbreviate(path, home: home))
        return "\(CommandVocabulary.Glyph.stopped.rawValue) \(shown) changed since you confirmed; nothing rewritten\n"
            + "\(CommandVocabulary.Glyph.next.rawValue) \(again)"
    }

    /// A host file changed after the import landed: no host was
    /// rewritten, and the person learns what is now in mcp.json.
    static func changedAfterImport(_ path: String, _ imports: MCPImportPlan, again: String, home: URL) -> String {
        guard imports.servers.isEmpty == false else { return changedSinceConfirmed(path, again: again, home: home) }
        let shown = MCPDisplayedText.field(MCPReview.abbreviate(path, home: home))
        var lines = ["\(CommandVocabulary.Glyph.stopped.rawValue) \(shown) changed since you confirmed; no host was rewritten"]
        let names = imports.servers.map { MCPDisplayedText.field($0.name) }.joined(separator: ", ")
        lines.append("  already in mcp.json: \(names)")
        let keys = imports.secrets.map { MCPDisplayedText.field($0.definition.name) }
        if keys.isEmpty == false {
            lines.append("  already in \(SecretKeychain.storeName): " + keys.joined(separator: ", "))
        }
        lines.append("\(CommandVocabulary.Glyph.next.rawValue) \(again)")
        return lines.joined(separator: "\n")
    }

    /// The one owner confirmation. With servers to import, it is the import's
    /// own review and confirmation, which also covers `rewrites`; with only
    /// host entries to point at servers mcp.json already has, it confirms
    /// those rewrites on their own, after the same integrity check.
    static func confirmAndImport(
        _ survey: MCPAdoptionSurvey, base: MCPRun.MCPStoredConfiguration, secrets: SecretsConfiguration,
        rewrites: [String], unchanged: () -> CommandFailure?, environment: MCPEnvironment,
        keepReview: (@Sendable (String) -> Void)? = nil,
        show: @escaping @Sendable (String) -> Void
    ) async -> Result<Void, CommandFailure> {
        guard survey.imports.servers.isEmpty else {
            return await MCPRun.commitImport(
                survey.imports, base: base, secrets: secrets, environment: environment,
                toolModeForFreshConfig: .search, routes: rewrites, stillConfirmed: unchanged, keepReview: keepReview, show: show
            ).mapError { failure in
                failure.message.hasPrefix(CommandVocabulary.Glyph.stopped.rawValue)
                    ? failure : CommandFailure("\(CommandVocabulary.Glyph.stopped.rawValue) \(failure.message)")
            }
        }
        // Only Codex commands for the person to run: nothing to confirm.
        guard rewrites.isEmpty == false else { return .success(()) }
        let integrity = MCPIntegrity.status(
            of: base.bytes, configDirectory: environment.configDirectory, signing: environment.approvalSigning)
        if let problem = integrity.problem {
            return .failure(CommandFailure(
                "\(CommandVocabulary.Glyph.stopped.rawValue) \(problem); nothing changed\n"
                    + "\(CommandVocabulary.Glyph.next.rawValue) \(CommandVocabulary.Command.mcp.invocation) trust"))
        }
        if case .failure(let failure) = await confirm(
            "route", rewrites, sheet: "point your apps' MCP servers at rv", environment: environment) { return .failure(failure) }
        keepReview?(rewrites.joined(separator: "\n") + "\n")
        return unchanged().map { .failure($0) } ?? .success(())
    }

    /// Asks the device owner to confirm `lines`; the reason carries their
    /// digest, and the sheet says `sheet` (the lines stay in the terminal).
    static func confirm(
        _ action: String, _ lines: [String], sheet: String, environment: MCPEnvironment
    ) async -> Result<Void, CommandFailure> {
        let body = lines.joined(separator: "\n")
        let reason = "rv: \(action) sha256 \(RVDigest.sha256Hex(Array(body.utf8)))\n\(body)"
        switch await environment.presence.confirm(reason, .deviceOwner(sheet: sheet)) {
        case .confirmed: return .success(())
        case .refused(let why):
            return .failure(CommandFailure("\(CommandVocabulary.Glyph.stopped.rawValue) not confirmed: \(why); nothing changed"))
        }
    }

    /// Writes exactly the rewrites the owner confirmed (`MCPAdoption.route`:
    /// a backup of every file first, and the manifest `rv mcp remove`
    /// undoes from), or none when a file changed since.
    static func route(
        _ survey: MCPAdoptionSurvey, preview: MCPRoutePreview, request: Request, environment: MCPEnvironment,
        reach: (apps: Int, servers: Int), took: () -> TimeInterval
    ) -> Result<String, CommandFailure> {
        let undo = MCPAdoptText.command("remove", typed: request.typed)
        let again = MCPAdoptText.command("add", typed: request.typed)
        switch MCPAdoption.route(preview, configDirectory: environment.configDirectory) {
        case .success(let result):
            // Codex entries rv could not rewrite as their own table.
            let rewritten = Set(preview.changes.filter { $0.host == .codex }.map(\.name))
            let manual = Set(survey.rows.filter { $0.host == .codex && $0.isAdopted && rewritten.contains($0.name) == false }.map(\.name))
            var lines = MCPAdoptText.hostLines(survey, manual: manual, joined: preview.joining)
            lines += MCPAdoptText.manualLines(preview.manualSteps)
            lines.append(request.keepLists
                ? MCPAdoptText.success(survey, manual: manual, took: took())
                : MCPAdoptText.success(apps: reach.apps, servers: reach.servers, took: took()))
            var undoLine = "  undo  \(undo)"
            if let backup = result.backups.first {
                let folder = MCPReview.abbreviate(PathText.deletingLastComponent(backup), home: environment.home)
                undoLine += " · backups in " + MCPDisplayedText.field(folder)
            }
            lines.append(undoLine)
            return .success(lines.joined(separator: "\n") + "\n")
        case .failure(.changed(let path)):
            return .failure(CommandFailure(changedAfterImport(path, survey.imports, again: again, home: environment.home)))
        case .failure(let error):
            var applied = Applied()
            if case .partial(let landed, _) = error {
                applied.changed = landed.changed
                applied.backups = landed.backups
            }
            return .failure(CommandFailure(stopped(error, applied: applied, undo: undo)))
        }
    }

    /// What already landed when a run stopped part way.
    struct Applied: Sendable {
        var changed: [String] = []
        var skipped: [String] = []
        var backups: [String] = []
        var manualSteps: [String] = []
    }

    static func stopped(_ error: MCPSetupError, applied: Applied, undo: String) -> String {
        var lines = ["\(CommandVocabulary.Glyph.stopped.rawValue) \(error.message)"]
        if applied.changed.isEmpty == false {
            lines.append("  \(applied.changed.count == 1 ? "1 entry already points" : "\(applied.changed.count) entries already point") at rv")
            lines.append("\(CommandVocabulary.Glyph.next.rawValue) \(undo)")
        }
        return lines.joined(separator: "\n")
    }

    /// `rv mcp remove [<host>]`: put back every host entry rv pointed at its
    /// gateway that is still as rv wrote it. Owner-only, like add.
    static func remove(
        hosts: Set<MCPHost>?, typed: String?, preview: Bool, environment: MCPEnvironment,
        show: @escaping @Sendable (String) -> Void
    ) async -> Result<String, CommandFailure> {
        let again = MCPAdoptText.command("remove", typed: typed)
        if preview == false, environment.hasTerminal() == false {
            return .failure(MCPRun.needsTerminal(MCPAdoptText.words("remove", typed: typed), "nothing changed"))
        }
        let records = MCPAdoption.setupRecords(configDirectory: environment.configDirectory)
        let selected = hosts.map { set in MCPHost.allCases.filter(set.contains) }
        let scopes: [MCPHost?] = selected.map { $0.map(Optional.some) } ?? [nil]
        let changes = scopes.flatMap { MCPAdoption.undoPreview(records: records, host: $0) }
        let relaid = Set(changes.map(\.path)).filter { MCPAdoption.isRelaid(URL(fileURLWithPath: $0)) }
        var lines = MCPAdoptText.removal(changes, relaid: relaid, hosts: selected ?? [], home: environment.home)
        guard changes.isEmpty == false else { return .success(lines.joined(separator: "\n") + "\n") }
        if preview {
            lines += ["  nothing changed yet", "\(CommandVocabulary.Glyph.next.rawValue) \(again)"]
            return .success(lines.joined(separator: "\n") + "\n")
        }
        show(lines.joined(separator: "\n") + "\n")
        if case .failure(let failure) = await confirm(
            "remove", Array(lines.dropFirst()), sheet: "give your apps their MCP servers back", environment: environment) {
            return .failure(failure)
        }
        var result = Applied()
        for host in scopes {
            switch MCPHostSetup.undo(host: host, servers: nil, configDirectory: environment.configDirectory) {
            case .success(let undone):
                result.changed += undone.changed
                result.skipped += undone.skipped
            case .failure(let error):
                return .failure(CommandFailure(stopped(error, applied: result, undo: again)))
            }
        }
        let changed = MCPHost.allCases.filter { host in changes.contains { $0.host == host } }
        return .success(MCPAdoptText.removed(changed: result.changed, skipped: result.skipped, hosts: changed)
            .joined(separator: "\n") + "\n")
    }

    /// After `rv setup`: one heading and the next command when any agent
    /// host has MCP servers that do not run through rv, else nil. Reads
    /// host configs only; nothing is started or written.
    static func setupHint(environment: MCPEnvironment, project: URL?, rvExecutable: String) -> String? {
        guard case .success(let base) = MCPRun.readSnapshot(environment),
            case .success(let secrets) = SecretsConfiguration.load(configDirectory: environment.configDirectory)
        else { return nil }
        let inventory = MCPInventory.discover(home: environment.home, project: project, environment: environment.processEnvironment)
        let survey = MCPAdoption.survey(
            entries: inventory.entries, configuration: base.configuration, secrets: secrets, rvExecutable: rvExecutable)
        guard survey.adopting > 0 else { return nil }
        return "\(CommandVocabulary.Glyph.rv.rawValue) rv found \(MCPAdoptText.servers(survey.found)) in "
            + "\(MCPAdoptText.hostList(survey.hosts)), \(survey.notGoverned) not governed\n"
            + "\(CommandVocabulary.Glyph.next.rawValue) \(MCPAdoptText.command("add", typed: nil))"
    }

    /// `claude`, `cursor`, … as `MCPHost`, or a usage error naming the hosts.
    static func host(_ word: String?) throws -> Set<MCPHost>? {
        guard let word else { return nil }
        guard let host = MCPHost(word: word) else {
            let known = ["claude"] + MCPHost.allCases.map(\.rawValue)
            throw ValidationError("no host named \(MCPDisplayedText.field(word)); hosts: \(known.joined(separator: ", "))")
        }
        return [host]
    }

    /// Glyphs coloured only when `fd` is a terminal, never under NO_COLOR or TERM=dumb.
    static func paint(_ text: String, fd: Int32 = STDOUT_FILENO) -> String {
        MCPAddInk.paint(text, palette: BoxInk.palette(
            isTerminal: isatty(fd) == 1, environment: ProcessInfo.processInfo.environment))
    }
}

struct MCPAdd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add",
        abstract: "Give every agent an MCP server: one rv knows by name, the setup you copied, or the ones your apps already have.")

    @Argument(help: ArgumentHelp(
        "A server (linear, notion, playwright…), or an app to take servers from (claude, cursor, codex…). Default: what you copied, else every app.",
        valueName: "name")) var host: String?
    @Option(name: .customLong("server"), help: "Only this server (repeatable).") var servers: [String] = []
    @Option(help: "Project directory for project-scoped configs. Default: current directory.") var project: String?
    @Option(help: "rv path the hosts should launch. Default: this rv.") var rvPath: String?
    @Flag(help: "Show what would change; change nothing.") var preview = false
    @Flag(help: "One row per server, with what it runs and what its seal lets it reach.") var details = false
    @Flag(help: "Keep each app's own server list (one rv entry per server) instead of one rv entry that serves them all.")
    var keepLists = false
    @Option(name: .customLong("client-id"), help: "The client ID a server gave you, when it signs in only apps it knows.") var clientID: String?

    func run() async throws {
        if try await addsServer() { return }
        let ctx = CommandContext.current(command: "mcp add", json: false, robot: false, plain: true, noColor: true)
        let environment = MCPEnvironment.live(home: try ctx.requireHome())
        let request = MCPAdoptRun.Request(
            hosts: try MCPAdoptRun.host(host), typed: host, servers: servers, project: MCPRun.projectURL(project),
            preview: preview, details: details, keepLists: keepLists,
            rvPath: rvPath ?? MCPRun.rvExecutablePath(environment: environment.processEnvironment),
            rvExecutable: MCPExecutable.currentPath())
        switch await MCPAdoptRun.add(
            request, environment: environment, show: { ctx.writeStdout(MCPAdoptRun.paint($0)) },
            ask: { MCPTerminalPicker.ask($0) }, restarter: .live, confirmRestart: { MCPTerminalPicker.confirmKey() })
        {
        case .failure(let failure): try ctx.fail(MCPAdoptRun.paint(failure.message + "\n", fd: STDERR_FILENO), exitCode: failure.exitCode)
        case .success(let text): ctx.writeStdout(MCPAdoptRun.paint(text))
        }
    }
}

extension MCPAdd {
    /// `rv mcp add linear`, or a setup on the clipboard. False when this is
    /// the other `rv mcp add`: taking in what the apps already have.
    private func addsServer() async throws -> Bool {
        let ctx = CommandContext.current(command: "mcp add", json: false, robot: false, plain: false, noColor: false)
        let screen = ProtectScreen(ctx: ctx)
        let home = try ctx.requireHome()
        let environment = MCPEnvironment.live(home: home)
        let clipboard = KeepClipboard.current(environment: ProcessInfo.processInfo.environment)
        var steps = screen.steps()
        let ask: MCPAddServerRun.Ask, copied: FoundKeyValue?
        if let host {
            switch try find(host, clipboard: clipboard, environment: environment, ctx: ctx, screen: screen, steps: &steps) {
            case nil: return false
            case .left: return true
            case .ask(let found, let value): (ask, copied) = (found, value)
            }
        } else {
            // Only a person's bare `rv mcp add` looks at the clipboard.
            guard servers.isEmpty, keepLists == false, details == false, CLIProcess.stdoutIsTTY(), MCPRun.controllingTerminalExists(),
                case .value(let value) = clipboard.read(), let text = String(data: value.bytes, encoding: .utf8)
            else { return false }
            switch MCPAddServerRun.ask(clipboard: text) {
            case .failure(.noServer): return false
            case .failure(let refusal):
                try ctx.fail(MCPAddServerText.stop(
                    "The setup you copied: " + MCPAddServerText.refusal(refusal), "Nothing changed.", ink: screen.ink).message + "\n")
            case .success(let found): (ask, copied) = (found, value)
            }
        }
        let executable = MCPExecutable.currentPath()
        let result = await MCPAddServerRun.run(
            MCPAddServerRun.Request(
                ask: ask, project: MCPRun.projectURL(project),
                rvPath: rvPath ?? MCPRun.rvExecutablePath(environment: environment.processEnvironment),
                rvExecutable: executable, preview: preview),
            environment: environment, steps: &steps, width: screen.width,
            seams: .live(home, executable: executable, clipboard: clipboard, copied: copied, clientID: clientID))
        switch result {
        // A step that stopped has said why already.
        case .failure(let failure) where failure.message.isEmpty: throw ExitCode(failure.exitCode)
        case .failure(let failure): try ctx.fail(failure.message + "\n", exitCode: failure.exitCode)
        case .success(false): throw ExitCode(1)
        case .success(true): return true
        }
    }

    private enum Found {
        case ask(MCPAddServerRun.Ask, copied: FoundKeyValue?)
        /// The person stopped waiting; nothing changed.
        case left
    }

    /// What a word after `rv mcp add` is: a setup rv kept, a server on its
    /// list, one an app already has, or a name rv waits to be given the
    /// setup of. Nil for an app's name.
    private func find(
        _ word: String, clipboard: KeepClipboard, environment: MCPEnvironment, ctx: CommandContext, screen: ProtectScreen,
        steps: inout InkSteps
    ) throws -> Found? {
        let ink = screen.ink
        if let kept = MCPAddServerRun.ask(kept: word, configDirectory: environment.configDirectory) { return .ask(kept, copied: nil) }
        switch MCPAddServerRun.ask(typed: word) {
        case .failure(let refusal)?:
            try ctx.fail(MCPAddServerText.stop(MCPAddServerText.refusal(refusal), "Nothing changed.", ink: ink).message + "\n")
        case .success(let found)?: return .ask(found, copied: nil)
        case nil: break
        }
        guard MCPHost(word: word) == nil else { return nil }
        let inventory = MCPInventory.discover(
            home: environment.home, project: MCPRun.projectURL(project), environment: environment.processEnvironment)
        if let installed = MCPAddServerRun.ask(installed: word, entries: inventory.entries) { return .ask(installed, copied: nil) }
        // rv waits only for a person at this terminal.
        guard preview == false, screen.animate, environment.hasTerminal(), MCPCopied.isName(word),
            InkPicker.available(environment: CLIProcess.environment())
        else { try ctx.fail(MCPAddServerText.unknown(word, ink: ink, width: screen.width)) }
        steps.line()
        if let meant = UnknownCommand.suggestion(for: word, among: MCPKnownServers.all.map(\.name)),
            InkChoice(ink: ink, question: "Did you mean \(meant)?", answers: ["Yes", "no"]).ask() == 0,
            case .success(let found)? = MCPAddServerRun.ask(typed: meant)
        {
            return .ask(found, copied: nil)
        }
        for line in MCPAddServerText.waiting(word) { steps.line(line) }
        var taken: (ask: MCPAddServerRun.Ask, value: FoundKeyValue)?
        steps.margin = "  "
        let wait = KeyWait(
            clipboard: clipboard, next: KeyWait.live(), words: "Waiting for you to copy it, or paste it here", under: "esc to stop",
            refusal: "rv can't find a server in that", takesLines: true)
        let end = wait.run(&steps, stamp: clipboard.stamp()) { value, pasted in
            guard let text = String(data: value.bytes, encoding: .utf8) else { return .keepWaiting(nil) }
            switch MCPAddServerRun.ask(copied: text, as: word) {
            case .success(var found):
                found.copied = pasted == false
                taken = (found, value)
                return .take
            case .failure(.noServer): return .keepWaiting(nil)
            case .failure(let refusal): return .keepWaiting(MCPAddServerText.refusal(refusal))
            }
        }
        steps.abandon()
        if let taken { return .ask(taken.ask, copied: taken.ask.copied ? taken.value : nil) }
        steps.line("  " + ink.detail(end == .tooLong ? "rv stopped waiting. Nothing changed." : "Nothing changed."))
        // Ctrl-C ends rv the way it ends anything else.
        if end == .quit { throw ExitCode(130) }
        return .left
    }
}

extension MCPAddServerRun.Seams {
    static func live(
        _ home: HomeDirectory, executable: String, clipboard: KeepClipboard, copied: FoundKeyValue?, clientID: String? = nil
    ) -> Self {
        let check = MCPAnswerCheck(executable: executable)
        return Self(
            signIn: { name, configuration, secrets in
                await MCPAddServerRun.signIn(name, clientID: clientID, configuration: configuration, secrets: secrets, home: home)
            },
            check: { await check.run($0) },
            wipe: { copied.map(clipboard.wipe) ?? false },
            boxes: { MCPAddServerRun.openBoxes(home) },
            ask: { $0.ask() }, restarter: .live)
    }
}

struct MCPRemove: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "remove",
        abstract: "Remove a server from every agent and box. Says who uses it and what goes with it, first.",
        discussion: """
            Only you can run it, in your own terminal, with Touch ID or your password:
              rv mcp remove linear
            rv deletes the server's sign-in and keeps its keys in rv keys. An app's name puts that
            app's own server list back as it was before rv: rv mcp remove cursor.
            """,
        aliases: ["forget", "rm", "delete"])

    @Argument(help: ArgumentHelp(
        "A server (linear), or an app to put back as it was (cursor). Left out at your terminal, rv lets you pick a server.",
        valueName: "name")) var name: String?
    @Flag(help: "Put every app's own server list back as it was before rv.") var apps = false
    @Flag(help: "Show what would change; change nothing.") var preview = false
    @Option(help: ArgumentHelp("rv path the apps launch. Default: this rv.", visibility: .hidden)) var rvPath: String?

    func validate() throws {
        guard apps, name != nil else { return }
        throw ValidationError("Say a name or --apps, not both.")
    }

    func run() async throws {
        let home = try CommandContext.requireHome(command: "mcp remove")
        let environment = MCPEnvironment.live(home: home)
        if apps { return try await putBack(nil, environment: environment) }
        let ctx = CommandContext.current(command: "mcp remove", json: false, robot: false, plain: false, noColor: false)
        let servers: [String]
        switch MCPRun.readSnapshot(environment) {
        case .failure(let failure): try ctx.failError("\(failure.message)")
        case .success(let loaded): servers = loaded.configuration.servers.map(\.name)
        }
        let screen = ProtectScreen(ctx: ctx)
        // A person at this terminal, not an agent, a pipe or a script.
        let here = screen.animate && environment.hasTerminal() && InkPicker.available(environment: CLIProcess.environment())
        let chosen: String
        if let name {
            switch MCPRemoveServerRun.target(name, servers: servers) {
            case .server(let server): chosen = server
            case .app(let app): return try await putBack(app, environment: environment)
            case .near(let meant):
                let shown = MCPDisplayedText.field(meant)
                let unknown = "  \(screen.ink.warn(MCPFixText.triangle)) rv has no server called \(MCPDisplayedText.field(name))"
                guard here else {
                    try ctx.fail(
                        unknown + ". Did you mean \(shown)?\n  \(screen.ink.hintMark) \(screen.ink.command("\(MCPRemoveServerRun.command) \(shown)"))\n",
                        exitCode: KeyNames.notFoundExitCode)
                }
                ctx.writeStdout("\n\(unknown)\n")
                guard InkChoice(ink: screen.ink, question: "Did you mean \(shown)?", answers: ["Yes", "no"]).ask() == 0 else {
                    return ctx.writeStdout("  " + screen.ink.detail("Nothing changed.") + "\n")
                }
                chosen = meant
            case .unknown:
                let failure = MCPRemoveServerRun.unknown(name, ink: screen.ink)
                try ctx.fail(failure.message + "\n", exitCode: failure.exitCode)
            }
        } else {
            guard here, servers.isEmpty == false else { throw MCPRemoveServerRun.nameMissing(servers) }
            guard let picked = MCPRemoveServerRun.choose(servers, ink: screen.ink) else {
                return ctx.writeStdout("  " + screen.ink.detail("Nothing changed.") + "\n")
            }
            chosen = picked
        }
        var steps = screen.steps()
        steps.line()
        let result = await MCPRemoveServerRun.run(
            chosen, environment: environment, rvPath: rvPath ?? MCPRun.rvExecutablePath(environment: environment.processEnvironment),
            rvExecutable: MCPExecutable.currentPath(), preview: preview, steps: &steps, width: screen.width, seams: .live(home))
        guard case .failure(let failure) = result else { return }
        // A step that stopped has said why already.
        guard failure.message.isEmpty == false else { throw ExitCode(failure.exitCode) }
        try ctx.fail(MCPAdoptRun.paint(failure.message + "\n", fd: STDERR_FILENO), exitCode: failure.exitCode)
    }

    /// The apps' own server lists as they were, one app's or every app's.
    private func putBack(_ app: MCPHost?, environment: MCPEnvironment) async throws {
        let ctx = CommandContext.current(command: "mcp remove", json: false, robot: false, plain: true, noColor: true)
        switch await MCPAdoptRun.remove(
            hosts: app.map { [$0] }, typed: name, preview: preview, environment: environment,
            show: { ctx.writeStdout(MCPAdoptRun.paint($0)) })
        {
        case .failure(let failure): try ctx.fail(MCPAdoptRun.paint(failure.message + "\n", fd: STDERR_FILENO), exitCode: failure.exitCode)
        case .success(let text): ctx.writeStdout(MCPAdoptRun.paint(text))
        }
    }
}
