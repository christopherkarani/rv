import Foundation
import RVDomain
import RVIsolation
import RVMCP
import RVPolicy
import RVSecrets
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
        /// A setup rv kept from before (`MCPKeptSetups`), put back as it was.
        var kept: MCPServerDefinition?
        /// The app whose own list it comes from.
        var from: MCPHost?
        /// The name the person typed, when rv had to wait for its setup.
        var typed: String?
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
        /// Asks the person one question; the last answer is always no.
        var ask: @Sendable (InkChoice) -> Int = { $0.answers.count - 1 }
        var restarter = MCPAppRestarter.none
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

    /// A server the person removed, or could not sign in to, by its name.
    static func ask(kept name: String, configDirectory: URL) -> Ask? {
        guard let kept = MCPKeptSetups(configDirectory: configDirectory).find(name) else { return nil }
        let transport: MCPTransport = kept.remote.map { .remote(url: $0.url.absoluteString) }
            ?? .stdio(command: kept.command, args: kept.args)
        let entry = MCPHostEntry(host: .cursor, scope: .user, configPath: "/kept", name: kept.name, transport: transport)
        return Ask(entries: [entry], kept: kept)
    }

    /// A server one app has in its own list, for every agent.
    static func ask(installed name: String, entries: [MCPHostEntry]) -> Ask? {
        guard let entry = entries.first(where: {
            $0.name.lowercased() == name.lowercased() && $0.governedServer == nil && $0.servesAll == false
                && $0.isDisabled == false && $0.unreadable == nil
        }) else { return nil }
        return Ask(entries: [entry], known: single([entry]), from: entry.host)
    }

    /// What the person copied after rv asked for `name`: one server goes by
    /// the name they typed.
    static func ask(copied text: String, as name: String) -> Result<Ask, MCPCopied.Refusal> {
        ask(clipboard: text).map { found in
            var found = found
            guard found.entries.count == 1, MCPCopied.isName(name) else { return found }
            found.typed = name
            if found.known == nil { found.entries[0].name = name }
            return found
        }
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
        let kept = ask.kept
        var adding: MCPAdoption.Adding
        switch MCPAdoption.adding(
            ask.entries, installed: inventory.entries, configuration: base.configuration, secrets: secrets, files: files,
            rvExecutable: request.rvExecutable, rvPath: request.rvPath,
            completing: { server in kept.map { put(back: $0, as: server.name) } ?? completed(server, known: known) })
        {
        case .failure(let error): return .failure(MCPAddServerText.stop(error.message, "Nothing changed.", ink: ink))
        case .success(let made): adding = made
        }
        // The rules the person had set for it come back with it.
        if let kept { for index in adding.plan.survey.imports.servers.indices { adding.plan.survey.imports.servers[index].tools = kept.tools } }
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

        // Signed in before the one confirmation; kept only after it. A
        // sign-in that fails adds nothing.
        var tokens: [(name: String, tokens: MCPOAuthTokens)] = []
        var after = base.configuration
        after.servers += survey.imports.servers
        for server in survey.imports.servers where signsInFirst(server, known: known) {
            let title = title(server, ask)
            steps.begin("Sign in to \(title) in your browser")
            switch await seams.signIn(server.name, after, secrets) {
            case .success(let issued):
                tokens.append((server.name, issued))
                steps.finish { .done("Signed in, in your browser", detail: Ink.worthTiming($0)) }
            // It answered without asking who you are.
            case .failure(let failure) where failure.signIn?.cause == .notNeeded:
                steps.finish { _ in .none }
            case .failure(let failure):
                let cause = failure.signIn?.cause ?? .tryAgain
                steps.finish { _ in .stopped(MCPSignInText.notAdded(title, address: server.remote?.url.host, cause)) }
                switch cause {
                case .serverSetup, .splitSignIn, .needsClientID:
                    for line in failure.signIn?.detail ?? [] { steps.line("    " + ink.detail(CLIErrorLine.sentence(line))) }
                case .notNeeded, .unreachable, .notFinished, .tryAgain: break
                }
                // The person doesn't copy the setup a second time.
                let keeps = known == nil && ask.from == nil && MCPKeptSetups(configDirectory: environment.configDirectory).keep(server)
                let name = MCPDisplayedText.field(known?.name ?? server.name)
                steps.line()
                if cause == .needsClientID {
                    steps.line("  " + MCPGlance.hint("rv mcp add \(name) --client-id <id>", "if it gave you one", ink))
                } else {
                    steps.line("  " + MCPGlance.hint(
                        "rv mcp add \(name)", keeps ? "try again, rv kept the \(server.remote == nil ? "setup" : "address")" : "try again", ink))
                }
                return .failure(CommandFailure(""))
            }
        }

        let again = (known?.name ?? kept?.name ?? ask.typed).map { "rv mcp add \(MCPDisplayedText.field($0))" } ?? "rv mcp add"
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
        for (name, issued) in tokens {
            if let failure = MCPRun.keep(issued, for: name, environment: environment) { return .failure(failure) }
        }
        for server in survey.imports.servers { MCPKeptSetups(configDirectory: environment.configDirectory).drop(server.name) }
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
            survey.imports.servers, adding: adding, preview: preview, ask: ask, configuration: after, secrets: secrets,
            environment: environment, seams: seams, steps: &steps, width: width))
    }

    /// The browser sign-in for a server that is not in mcp.json yet.
    static func signIn(
        _ name: String, clientID: String? = nil, configuration: MCPConfiguration, secrets: SecretsConfiguration, home: HomeDirectory
    ) async -> Result<MCPOAuthTokens, CommandFailure> {
        await withCheckedContinuation { done in
            // The flow waits on the browser, so off the cooperative pool.
            Thread.detachNewThread {
                done.resume(returning: MCPRun.signIn(
                    to: name, clientID: clientID, configuration: configuration, secrets: secrets, resolver: .live(home: home.rawValue),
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
        _ servers: [MCPServerDefinition], adding: MCPAdoption.Adding, preview: MCPRoutePreview, ask: Ask, configuration: MCPConfiguration,
        secrets: SecretsConfiguration, environment: MCPEnvironment, seams: Seams,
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
        let serving = MCPHost.allCases.filter(preview.serving.contains), joining = MCPHost.allCases.filter(preview.joining.contains)
        if good.isEmpty == false {
            let tools = good.reduce(0) { count, server in
                if case .answers(let tools)? = answers[server.name] { count + tools } else { count }
            }
            let words = MCPAddServerText.nowHas(good.map(\.name), of: servers.count, serving: serving, joining: joining)
            steps.finish { _ in .done(words, detail: MCPAddServerText.gained(tools, restart: joining.isEmpty == false)) }
            for line in MCPAddServerText.reach(preview, boxes: seams.boxes(), home: environment.home, ink: ink, width: width) {
                steps.line(line)
            }
        } else {
            steps.finish { _ in .none }
        }
        for server in asked {
            guard let answer = answers[server.name] else { continue }
            let before = environment.oauthTokens.holds(server.name)
            for line in MCPFixText.problem(server.name, answer, signedInBefore: before, ink: ink) { steps.line(line) }
        }
        for line in MCPAddServerText.missing(adding.missing, ink: ink) { steps.line(line) }
        if good.isEmpty == false { restart(joining, steps: &steps, seams: seams, width: width) }
        if good.count == servers.count {
            steps.line()
            if let question = ask.known.flatMap(MCPAddServerText.question) {
                steps.line("  \(ink.hintMark) Ask any of them: \(ink.name(question))")
            } else if let first = good.first {
                steps.line("  " + MCPGlance.hint("rv mcp \(MCPDisplayedText.field(first.name))", "what it can touch", ink))
            }
        }
        return good.count == servers.count
    }

    /// An app reads its server list when it starts, so one that never had
    /// rv's entry needs one restart, its last. Open ones are offered it.
    private static func restart(_ joining: [MCPHost], steps: inout InkSteps, seams: Seams, width: Int) {
        guard joining.isEmpty == false else { return }
        let ink = steps.ink
        let open = seams.restarter.running(joining), rest = joining.filter { open.contains($0) == false }
        func say(_ text: String) {
            for line in Ink.wrapped(text, width: max(20, width - 2), maxLines: 3) { steps.line("  " + line) }
        }
        steps.line()
        if rest.isEmpty == false {
            say("\(MCPAdoptText.spelledList(rest.map(\.displayName))) \(rest.count == 1 ? "gets" : "get") it the next time you start \(rest.count == 1 ? "it" : "them").")
        }
        guard open.isEmpty == false else { return }
        let names = MCPAdoptText.spelledList(open.map(\.displayName)), one = open.count == 1
        say("\(names) \(one ? "needs one restart, its" : "need one restart, their") last.")
        guard seams.ask(InkChoice(ink: ink, question: "Restart \(one ? "it" : "them")?", answers: ["Yes", "later"])) == 0 else {
            steps.line("  " + ink.detail("Restart \(one ? "it" : "them") when you're ready."))
            return
        }
        steps.begin("Restarting \(names)")
        let failed = seams.restarter.restart(open), back = open.filter { failed.contains($0) == false }
        steps.finish { _ in
            back.isEmpty ? .none : .done("\(MCPAdoptText.spelledList(back.map(\.displayName))) \(back.count == 1 ? "has" : "have") it too")
        }
        if failed.isEmpty == false {
            steps.line("  \(ink.warn(MCPFixText.triangle)) Restart \(MCPAdoptText.spelledList(failed.map(\.displayName))) yourself, then \(failed.count == 1 ? "it has" : "they have") it too")
        }
    }

    /// `kept` under the name it gets now.
    private static func put(back kept: MCPServerDefinition, as name: String) -> MCPServerDefinition {
        var server = kept
        server.name = name
        return server
    }

    /// As people say it: `Linear`, `RevenueCat` when rv's key list knows
    /// the word, else the server's own name.
    static func title(_ server: MCPServerDefinition, _ ask: Ask) -> String {
        ask.known?.title ?? title(server.name)
    }

    static func title(_ name: String) -> String {
        MCPDisplayedText.field(MCPKnownServers.find(name)?.title ?? spelled[name.lowercased()] ?? KeyBook.find(name)?.title ?? name)
    }

    /// Makers whose name is not spelled the way it is typed, and who have
    /// no key of their own in rv's list.
    private static let spelled = ["revenuecat": "RevenueCat", "posthog": "PostHog", "hubspot": "HubSpot", "clickup": "ClickUp"]

    /// Whether rv asks a server how it signs people in before adding it:
    /// every address but this Mac's own, where nothing signs in and the
    /// program behind it may just not be open.
    static func signsInFirst(_ server: MCPServerDefinition, known: MCPKnownServer?) -> Bool {
        guard wantsSignIn(server), let host = server.remote?.url.host, ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) == false
        else { return false }
        return known?.signsIn ?? true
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

    /// Why it stopped, and the command that comes next.
    static func stop(_ what: String, next command: String, ink: Ink) -> CommandFailure {
        CommandFailure("  \(ink.stopped) \(what)\n    \(ink.hintMark) \(ink.command(command))")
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

    /// The word is nothing rv knows, and rv waits for its setup.
    static func waiting(_ word: String) -> [String] {
        ["  \(MCPDisplayedText.field(word)) isn't on rv's checked list.", "  Copy its address or setup from its site."]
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
        if let from = ask.from, let server = imports.servers.first {
            var lines = ["  \(ink.done) \(ink.name(MCPDisplayedText.field(server.name)))  \(ink.detail("already in \(from.displayName), now for every agent"))"]
            if server.remote == nil { lines += runs(server, ink: ink, width: width) }
            return lines
        }
        return imports.servers.flatMap { server -> [String] in
            let name = MCPDisplayedText.field(server.name)
            // What the person was asked to copy is named as copied.
            let copied = ask.typed.map { _ in MCPAddServerRun.title(server, ask) }
            let keys = imports.secrets.filter { server.secrets.values.contains($0.definition.name) || header(server, $0.definition.name) }.count
            let inside = keys == 0 ? "" : "  " + ink.detail(keys == 1 ? "and the key inside it" : "and the \(keys) keys inside it")
            if let host = server.remote?.url.host {
                let words = copied.map { "You copied \(possessive($0)) server" } ?? ink.name(name)
                return ["  \(ink.done) \(words)  \(ink.detail(host))\(inside)"]
            }
            let words = copied.map { "You copied \(possessive($0)) setup" } ?? ink.name(name)
            return ["  \(ink.done) \(words)\(inside)"] + runs(server, ink: ink, width: width)
        }
    }

    /// The command a local server runs, always shown before Touch ID.
    private static func runs(_ server: MCPServerDefinition, ink: Ink, width: Int) -> [String] {
        Ink.wrapped("runs " + MCPDisplayedText.field(MCPAdoption.shown(server)), width: max(20, width - 6), maxLines: 3)
            .map { "    " + ink.detail($0) }
    }

    private static func header(_ server: MCPServerDefinition, _ key: String) -> Bool {
        server.remote?.headers.values.contains { $0.contains("${secret:\(key)}") } ?? false
    }

    /// `Linear's`, `Hugging Face's`, `Chrome DevTools'`.
    static func possessive(_ name: String) -> String { name + (name.hasSuffix("s") ? "'" : "'s") }

    static func tools(_ count: Int) -> String { count == 1 ? "1 tool" : "\(count) tools" }

    /// `26 tools, no restart`: what the agents gained.
    static func gained(_ tools: Int, restart: Bool) -> String? {
        let parts = (tools > 0 ? [Self.tools(tools)] : []) + (restart ? [] : ["no restart"])
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// Who has it this second. An app that joins rv with this server has it
    /// after one restart, so it is not in this sentence.
    static func nowHas(_ good: [String], of all: Int, serving: [MCPHost], joining: [MCPHost]) -> String {
        guard joining.isEmpty == false else { return everyAgent(good, of: all) }
        let what = all == 1 ? "it" : MCPAdoptText.spelledList(good.map(MCPDisplayedText.field))
        guard serving.isEmpty == false else {
            return "\(all == 1 ? MCPDisplayedText.field(good[0]) : what) \(good.count == 1 ? "works" : "work")"
        }
        return "\(MCPAdoptText.spelledList(serving.map(word))) \(serving.count == 1 ? "has" : "have") \(what) now"
    }

    static func everyAgent(_ good: [String], of all: Int) -> String {
        all == 1 ? "Every agent has it now"
            : good.count == all ? "Every agent has all \(all) now"
            : "Every agent has \(MCPAdoptText.spelledList(good.map(MCPDisplayedText.field))) now"
    }

    /// `claude · codex · cursor · 4 more · the box in ~/shop`, then the
    /// apps whose settings rv could not change. Apps that join with this
    /// server are named in the restart line instead.
    static func reach(_ preview: MCPRoutePreview, boxes: [String], home: URL, ink: Ink, width: Int) -> [String] {
        let have = MCPHost.allCases.filter(preview.serving.contains)
        // The sentence above named them already, unless it said "every agent".
        let apps = preview.joining.isEmpty ? MCPServerFacts.names(have) : nil
        let parts = [apps, MCPServerFacts.boxes(boxes, home: home)].compactMap { $0 }
        var lines = parts.isEmpty ? [] : ["    " + ink.detail(parts.joined(separator: " · "))]
        for (path, reason) in preview.unwritable.sorted(by: { $0.key < $1.key }) {
            lines += Ink.wrapped(
                "\(MCPDisplayedText.field(MCPReview.abbreviate(path, home: home))): \(MCPDisplayedText.field(reason))",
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
