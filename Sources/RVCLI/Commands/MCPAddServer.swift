import Foundation
import RVDomain
import RVIsolation
import RVMCP
import RVPolicy
import RVTheme

/// `rv mcp add linear`, and `rv mcp add` with a server's setup on the
/// clipboard: one server (or the few a README lists) for every agent on
/// this Mac, behind one Touch ID. What was copied is read as data and never
/// run (`MCPCopied`); a name is looked up only in rv's checked list. The
/// last line is printed after the server answered.
enum MCPAddServerRun {
    /// What the person asked for.
    struct Ask: Sendable, Equatable {
        var entries: [MCPHostEntry]
        /// rv's checked list has it; nil for a copied one.
        var known: MCPKnownServer?
        /// It came off the clipboard, so a key in it is wiped afterwards.
        var copied = false
    }

    struct Request: Sendable {
        var ask: Ask
        var project: URL?
        var rvPath: String
        var rvExecutable: String
        var preview = false
    }

    struct Seams: Sendable {
        /// The browser sign-in, before anything is stored.
        var signIn: @Sendable (String, MCPConfiguration, SecretsConfiguration) async -> Result<MCPOAuthTokens, CommandFailure>
        var check: @Sendable ([MCPServerDefinition]) async -> [String: MCPAnswer]
        /// Empties the clipboard while it still holds what was read.
        var wipe: @Sendable () -> Bool = { false }
        /// Folders with a box open now.
        var boxes: @Sendable () -> [String] = { [] }
    }

    /// A word after `rv mcp add`: a server on rv's list, or a setup given
    /// as one quoted argument or an address. Nil when it is neither.
    static func ask(typed word: String) -> Result<Ask, MCPCopied.Refusal>? {
        if let known = MCPKnownServers.find(word) {
            let entry = MCPHostEntry(
                host: .cursor, scope: .user, configPath: "/copied", name: known.name, transport: known.transport)
            return .success(Ask(entries: [entry], known: known))
        }
        guard word.contains(" ") || word.contains("://") || word.hasPrefix("{") else { return nil }
        return MCPCopied.read(word).map { Ask(entries: $0, known: single($0)) }
    }

    /// What is on the clipboard, when it is a server's setup.
    static func ask(clipboard text: String) -> Result<Ask, MCPCopied.Refusal> {
        MCPCopied.read(text).map { Ask(entries: $0, known: single($0), copied: true) }
    }

    /// The server on rv's list that one copied entry is: the same address
    /// or the same package, never the name alone.
    static func single(_ entries: [MCPHostEntry]) -> MCPKnownServer? {
        guard entries.count == 1, let entry = entries.first else { return nil }
        return MCPKnownServers.all.first { known in
            switch (known.transport, entry.transport) {
            case (.remote(let mine), .remote(let theirs)): return trimmed(mine) == trimmed(theirs)
            case (.stdio(let command, let args), .stdio(let copied, let words)): return command == copied && args == words
            default: return false
            }
        }
    }

    private static func trimmed(_ url: String) -> String { url.hasSuffix("/") ? String(url.dropLast()) : url }

    /// Returns false when the server is in but still needs the person.
    static func run(
        _ request: Request, environment: MCPEnvironment, steps: inout InkSteps, width: Int, seams: Seams
    ) async -> Result<Bool, CommandFailure> {
        let ink = steps.ink
        if request.preview == false, environment.hasTerminal() == false {
            return .failure(MCPRun.needsTerminal("add", "nothing changed"))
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
        steps.margin = "  "
        steps.line()

        var ask = request.ask
        if let entry = ask.entries.first(where: { MCPAdoption.blankArgument($0) != nil }), let blank = MCPAdoption.blankArgument(entry) {
            return .failure(MCPAddServerText.stop(
                "\(MCPDisplayedText.field(entry.name))'s setup has a blank to fill in: \(MCPDisplayedText.field(blank))",
                "Fill it in, copy it again, then rv mcp add.", ink: ink))
        }
        // The same server again is not an error, and not a second copy.
        let had = ask.entries.filter { MCPAdoption.hasSame($0, base.configuration) }
        ask.entries.removeAll { entry in had.contains(entry) }
        for entry in had {
            let name = MCPDisplayedText.field(entry.name)
            steps.line("  \(ink.done) Your agents already have \(ink.name(name))  \(ink.detail("rv mcp \(name)"))")
        }
        guard ask.entries.isEmpty == false else { return .success(true) }
        ask.entries = ask.entries.map { renamed($0, taken: Set(base.configuration.servers.map(\.name))) }

        let inventory = MCPInventory.discover(
            home: environment.home, project: request.project, environment: environment.processEnvironment)
        let files = MCPHostFile.all(home: environment.home, project: request.project, environment: environment.processEnvironment)
        let known = ask.known
        let adding: MCPAdoption.Adding
        switch MCPAdoption.adding(
            ask.entries, installed: inventory.entries, configuration: base.configuration, secrets: secrets, files: files,
            rvExecutable: request.rvExecutable, rvPath: request.rvPath,
            completing: { completed($0, known: known) })
        {
        case .failure(let error): return .failure(MCPAddServerText.stop(error.message, "Nothing changed.", ink: ink))
        case .success(let made): adding = made
        }
        let (survey, preview) = (adding.plan.survey, adding.plan.preview)
        if let skipped = survey.imports.skipped.first {
            return .failure(MCPAddServerText.stop(
                "rv can't take \(MCPDisplayedText.field(skipped.name)): \(MCPDisplayedText.field(skipped.reason))",
                "Nothing changed.", ink: ink))
        }
        for line in MCPAddServerText.found(ask, survey.imports, ink: ink, width: width) { steps.line(line) }
        if request.preview {
            steps.line()
            steps.line("  " + ink.detail("Nothing changed yet."))
            return .success(true)
        }

        // Signed in before the one confirmation; kept only after it.
        var tokens: (name: String, tokens: MCPOAuthTokens)?
        var after = base.configuration
        after.servers += survey.imports.servers
        if let known, known.signsIn, let server = survey.imports.servers.first, wantsSignIn(server) {
            steps.begin("Sign in to \(known.title) in your browser")
            switch await seams.signIn(server.name, after, secrets) {
            case .success(let issued):
                tokens = (server.name, issued)
                steps.finish { .done("Signed in, in your browser", detail: Ink.worthTiming($0)) }
            case .failure(let failure):
                steps.finish { _ in .stopped("\(known.title) didn't sign you in. Nothing changed.") }
                for line in failure.signIn?.detail ?? [] { steps.line("    " + ink.detail(CLIErrorLine.sentence(line))) }
                return .failure(CommandFailure("  \(ink.hint("Try again:", command: "rv mcp add \(known.name)"))"))
            }
        }

        let again = known.map { "rv mcp add \($0.name)" } ?? "rv mcp add"
        steps.begin("Waiting for Touch ID")
        let rewrites = MCPAdoptText.diff(preview.changes, relaid: preview.relaid, home: environment.home)
        if case .failure(let failure) = await MCPAdoptRun.confirmAndImport(
            survey, base: base, secrets: secrets, rewrites: rewrites,
            unchanged: {
                preview.changedPath().map { CommandFailure(MCPAdoptRun.changedSinceConfirmed($0, again: again, home: environment.home)) }
            },
            environment: environment, keepReview: { MCPAdoptRun.keep(review: $0, survey: survey, environment: environment) },
            show: { _ in })
        {
            steps.finish { _ in .stopped("Not approved. Nothing changed.") }
            return .failure(failure)
        }
        steps.finish { _ in .done("Touch ID") }
        if let tokens, let failure = MCPRun.keep(tokens.tokens, for: tokens.name, environment: environment) { return .failure(failure) }
        if case .failure(let error) = MCPAdoption.route(preview, configDirectory: environment.configDirectory) {
            if case .changed(let path) = error {
                return .failure(CommandFailure(MCPAdoptRun.changedAfterImport(path, survey.imports, again: again, home: environment.home)))
            }
            return .failure(MCPAddServerText.stop(error.message, "It is in rv, but some apps don't have it yet: rv mcp fix", ink: ink))
        }
        if survey.imports.secrets.isEmpty == false {
            let one = survey.imports.secrets.count == 1
            let wiped = ask.copied && seams.wipe()
            steps.finish { _ in .done("Key\(one ? "" : "s") moved to rv keys", detail: wiped ? "clipboard wiped" : nil) }
        }
        return .success(await answer(
            survey.imports.servers, adding: adding, preview: preview, configuration: after, secrets: secrets, known: known,
            environment: environment, seams: seams, steps: &steps, width: width))
    }

    /// The browser sign-in for a server that is not in mcp.json yet.
    static func signIn(
        _ name: String, configuration: MCPConfiguration, secrets: SecretsConfiguration, home: HomeDirectory
    ) async -> Result<MCPOAuthTokens, CommandFailure> {
        await withCheckedContinuation { done in
            // The flow waits on the browser, so off the cooperative pool.
            Thread.detachNewThread {
                done.resume(returning: MCPRun.signIn(
                    to: name, configuration: configuration, secrets: secrets, resolver: .live(home: home.rawValue),
                    flow: MCPOAuthFlow(present: { MCPConnect.open($0) })))
            }
        }
    }

    /// Folders with a box open now.
    static func openBoxes(_ home: HomeDirectory) -> [String] {
        #if os(macOS)
        BoxRun.listings(home: home).filter { $0.state == .open }.map(\.project)
        #else
        []
        #endif
    }

    /// Asks each new server for its tools, then says who has it.
    private static func answer(
        _ servers: [MCPServerDefinition], adding: MCPAdoption.Adding, preview: MCPRoutePreview, configuration: MCPConfiguration,
        secrets: SecretsConfiguration, known: MCPKnownServer?, environment: MCPEnvironment, seams: Seams,
        steps: inout InkSteps, width: Int
    ) async -> Bool {
        let ink = steps.ink
        // One with its key still missing can't answer yet: say what it needs.
        let waiting = Set(adding.missing.map(\.server))
        let asked = servers.filter { waiting.contains($0.name) == false }
        var answers: [String: MCPAnswer] = [:]
        if asked.isEmpty == false {
            steps.begin("Asking \(asked.count == 1 ? MCPDisplayedText.field(asked[0].name) : "them") for \(asked.count == 1 ? "its" : "their") tools")
            answers = await seams.check(asked)
            // A site rv didn't know wants a sign-in, once.
            for server in asked where answers[server.name] == .needsSignIn && wantsSignIn(server) {
                steps.abandon()
                let name = MCPDisplayedText.field(server.name)
                steps.begin("Sign in to \(name) in your browser")
                if case .success(let issued) = await seams.signIn(server.name, configuration, secrets),
                    MCPRun.keep(issued, for: server.name, environment: environment) == nil
                {
                    steps.finish { .done("Signed in, in your browser", detail: Ink.worthTiming($0)) }
                    steps.begin("Asking \(name) for its tools")
                    answers.merge(await seams.check([server])) { $1 }
                } else {
                    steps.finish { _ in .watched("\(name) is still signed out") }
                }
            }
        }
        MCPHealthFile(configDirectory: environment.configDirectory).note(answers.mapValues(\.health))
        let good = asked.filter { answers[$0.name]?.isAnswering == true }
        if good.isEmpty == false {
            steps.finish { _ in .done(MCPAddServerText.everyAgent(good.map(\.name), of: servers.count)) }
            for line in MCPAddServerText.reach(preview, boxes: seams.boxes(), home: environment.home, ink: ink, width: width) {
                steps.line(line)
            }
        } else {
            steps.finish { _ in .none }
        }
        for server in asked {
            guard let answer = answers[server.name] else { continue }
            for line in MCPFixText.problem(server.name, answer, ink: ink) { steps.line(line) }
        }
        for line in MCPAddServerText.missing(adding.missing, ink: ink) { steps.line(line) }
        if good.count == servers.count, let ask = known.flatMap(MCPAddServerText.question) {
            steps.line()
            steps.line("  \(ink.hintMark) Ask any of them: \(ink.name(ask))")
        }
        return good.count == servers.count
    }

    /// A remote server that brings no Authorization header of its own.
    static func wantsSignIn(_ server: MCPServerDefinition) -> Bool {
        server.remote.map { $0.headers.keys.contains { $0.lowercased() == "authorization" } == false } ?? false
    }

    /// `linear-2` when mcp.json has another server called linear.
    static func renamed(_ entry: MCPHostEntry, taken: Set<String>) -> MCPHostEntry {
        guard taken.contains(entry.name) else { return entry }
        var entry = entry
        let name = entry.name
        entry.name = (2...99).map { "\(name)-\($0)" }.first { taken.contains($0) == false } ?? name
        return entry
    }

    /// What rv knows about a new server that its setup does not say: the
    /// site its key's provider answers on. A local server rv knows nothing
    /// about may call any site, and every site is logged; its files stay
    /// sealed either way.
    static func completed(_ server: MCPServerDefinition, known: MCPKnownServer?) -> MCPServerDefinition {
        if let known { return known.completing(server, keptKeys: Set([known.key?.variable].compactMap { $0 })) }
        guard server.remote == nil, var sandbox = server.sandbox else { return server }
        var server = server
        let sites = server.secrets.keys.compactMap { variable in
            KnownSecretDefaults.boxGateway(for: variable).flatMap { URL(string: $0.upstream)?.host }
        }
        for site in sites.sorted() where sandbox.hosts.contains(site) == false { sandbox.hosts.append(site) }
        if sites.isEmpty { sandbox.enforcement = .audit }
        server.sandbox = sandbox
        return server
    }
}

extension MCPAnswer {
    /// What the health file keeps of an answer.
    var health: MCPServerHealth {
        switch self {
        case .answers: .up
        case .needsSignIn: .signedOut
        case .needsDocker, .silent: .down
        }
    }
}

enum MCPAddServerText {
    /// Why it stopped, and in grey what to do.
    static func stop(_ what: String, _ next: String, ink: Ink) -> CommandFailure {
        CommandFailure("  \(ink.stopped) \(what)\n    \(ink.detail(next))")
    }

    static func refusal(_ refusal: MCPCopied.Refusal) -> String {
        switch refusal {
        case .noServer: "rv can't find a server in that"
        case .unusable(let why): why
        }
    }

    /// A word that is no app and no server on rv's list.
    static func unknown(_ word: String, ink: Ink, width: Int) -> String {
        let names = MCPKnownServers.all.map(\.name).joined(separator: " · ")
        let lines = ["  \(ink.stopped) rv doesn't know a server called \(ink.name(MCPDisplayedText.field(word)))"]
            + ["    " + ink.detail("Copy its setup from its site, then") + " " + ink.command("rv mcp add"), "", "  By name:"]
            + Ink.wrapped(names, width: max(20, width - 6), maxLines: 6).map { "    " + ink.detail($0) }
        return lines.joined(separator: "\n") + "\n"
    }

    /// `✓ Linear's own server  mcp.linear.app`, or `✓ resend  and the key
    /// inside it` with what it will run in grey under it.
    static func found(_ ask: MCPAddServerRun.Ask, _ imports: MCPImportPlan, ink: Ink, width: Int) -> [String] {
        if let known = ask.known, let server = imports.servers.first {
            if let host = server.remote?.url.host {
                return ["  \(ink.done) \(possessive(known.title)) own server  \(ink.detail(host))"]
            }
            return ["  \(ink.done) \(known.title)'s standard package  \(ink.detail(MCPDisplayedText.field(MCPAdoption.shown(server))))"]
        }
        return imports.servers.flatMap { server -> [String] in
            let name = MCPDisplayedText.field(server.name)
            let keys = imports.secrets.filter { server.secrets.values.contains($0.definition.name) || header(server, $0.definition.name) }.count
            let inside = keys == 0 ? "" : "  " + ink.detail(keys == 1 ? "and the key inside it" : "and the \(keys) keys inside it")
            if let host = server.remote?.url.host { return ["  \(ink.done) \(ink.name(name))  \(ink.detail(host))\(inside)"] }
            var lines = ["  \(ink.done) \(ink.name(name))\(inside)"]
            lines += Ink.wrapped("runs " + MCPDisplayedText.field(MCPAdoption.shown(server)), width: max(20, width - 6), maxLines: 3)
                .map { "    " + ink.detail($0) }
            return lines
        }
    }

    private static func header(_ server: MCPServerDefinition, _ key: String) -> Bool {
        server.remote?.headers.values.contains { $0.contains("${secret:\(key)}") } ?? false
    }

    /// `Linear's`, `Hugging Face's`, `Chrome DevTools'`.
    static func possessive(_ name: String) -> String { name + (name.hasSuffix("s") ? "'" : "'s") }

    static func everyAgent(_ good: [String], of all: Int) -> String {
        all == 1 ? "Every agent has it now"
            : good.count == all ? "Every agent has all \(all) now"
            : "Every agent has \(MCPAdoptText.spelledList(good.map(MCPDisplayedText.field))) now"
    }

    /// `claude · codex · cursor · 4 more · the box in ~/shop`, then the
    /// apps that start using rv only after one restart.
    static func reach(_ preview: MCPRoutePreview, boxes: [String], home: URL, ink: Ink, width: Int) -> [String] {
        let have = MCPHost.allCases.filter { preview.serving.contains($0) || preview.joining.contains($0) }.map(word)
        var parts = Array(have.prefix(3))
        if have.count > 3 { parts.append("\(have.count - 3) more") }
        let places = boxes.map { MCPDisplayedText.field(MCPRun.abbreviate($0, home: home)) }
        if places.count == 1 { parts.append("the box in \(places[0])") } else if places.count > 1 { parts.append("\(places.count) boxes") }
        var lines = parts.isEmpty ? [] : ["    " + ink.detail(parts.joined(separator: " · "))]
        let first = MCPHost.allCases.filter(preview.joining.contains).map(word)
        if first.isEmpty == false {
            lines.append("    " + ink.detail("restart \(MCPAdoptText.spelledList(first)) once, the last time a new server needs it"))
        }
        for (path, reason) in preview.unwritable.sorted(by: { $0.key < $1.key }) {
            lines += Ink.wrapped(
                "\(MCPDisplayedText.field(MCPRun.abbreviate(path, home: home))): \(MCPDisplayedText.field(reason))",
                width: max(20, width - 6), maxLines: 3
            ).enumerated().map { "  \($0.offset == 0 ? ink.warn(MCPFixText.triangle) : " ") \(ink.detail($0.element))" }
        }
        return lines
    }

    /// `claude` for Claude Code: the word a person types.
    static func word(_ host: MCPHost) -> String {
        switch host {
        case .claudeCode: "claude"
        case .claudeDesktop: "claude desktop"
        default: host.rawValue
        }
    }

    static func missing(_ missing: [MCPAdoption.MissingKey], ink: Ink) -> [String] {
        missing.flatMap { need in
            let service = KeyBook.service(named: need.key)
            let word = KeyBook.find(need.key)?.id ?? need.key
            return [
                "  \(ink.warn(MCPFixText.triangle)) \(MCPDisplayedText.field(need.server)) needs your \(service.title) key, then it starts on its own",
                "    \(ink.hintMark) \(ink.command("rv keys add \(word)"))",
            ]
        }
    }

    /// Something to try it with, for the servers rv knows best.
    static func question(_ known: MCPKnownServer) -> String? {
        switch known.name {
        case "linear": "what's on my list in Linear?"
        case "notion": "find my notes about the launch in Notion"
        case "sentry": "what broke today in Sentry?"
        case "vercel": "did my last Vercel deploy work?"
        case "stripe": "how many customers do I have in Stripe?"
        case "supabase": "what tables are in my Supabase project?"
        case "github": "which of my GitHub pull requests are waiting?"
        case "context7": "check the current docs with Context7"
        case "perplexity": "ask Perplexity what changed in Swift 6.4"
        case "playwright", "puppeteer", "chrome-devtools": "open my site and take a screenshot"
        default: nil
        }
    }
}
