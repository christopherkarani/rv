#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVIsolation
import RVSecrets
import RVTheme

/// An agent's first run, when it needs a key rv doesn't have: the page
/// opens, and rv waits for the key to be copied or pasted, asks the
/// provider if it works and keeps it (approved page, 22 Dec 2026). `rv agy`,
/// `rv opencode`, `rv pi` and `rv auth codex login --api-key` share it.
enum KeyFirstRun {
    struct Ask {
        /// The word its login goes by: `agy`.
        var agent: String
        /// `Antigravity`.
        var name: String
        /// `Gemini`, `OpenAI or Anthropic`.
        var shortName: String
        /// The one service whose key it takes, where there is one.
        var service: KeyService?
        /// After `esc to stop`.
        var note: String?
        var recipe: AgentLoginRecipe
        /// The login a value is stored as.
        var provider: @Sendable (Data) -> LoginProvider?

        /// Nil for an agent that signs itself in.
        init?(_ agent: BoxAgentLogin) {
            switch agent {
            case .claude, .pi: return nil
            case .agy:
                (name, shortName, service) = ("Antigravity", "Gemini", KeyBook.find("gemini"))
                note = "your Google sign-in won't work in a box"
            case .codex: (name, shortName, service) = ("Codex", "OpenAI", KeyBook.find("openai"))
            case .opencode: (name, shortName) = ("OpenCode", "OpenAI or Anthropic")
            }
            self.agent = agent.rawValue
            recipe = agent.recipe
            if agent == .opencode {
                provider = { LoginProvider.openCodeKey($0) }
            } else {
                provider = { _ in LoginProvider.agentLogin(agent) }
            }
        }

        /// Pi, once a provider was picked.
        init(pi service: KeyService, name: String, variable: String) {
            agent = "pi"
            self.name = "Pi"
            shortName = name
            self.service = service
            recipe = BoxAgentLogin.pi.recipe
            provider = { _ in LoginProvider.named(variable) }
        }

        /// Keeps `value` the way `rv auth agy login` does. The secret's name.
        func store(_ value: Data, origin: String, environment: SecretsEnvironment) -> Result<String, CommandFailure> {
            guard let provider = provider(value) else { return .failure("rv's provider catalog did not load; nothing was stored") }
            return LoginRun.connect(provider: provider.id, value: value, origin: origin, environment: environment).map { _ in provider.secretName }
        }
    }

    struct Seams {
        var clipboard: KeepClipboard
        var open: @Sendable (URL) -> Bool
        var checker: KeyChecker
        var next: @Sendable () -> KeyArrival
    }

    enum End: Equatable {
        /// The name it is kept under.
        case kept(String)
        case without
        /// Ctrl-C.
        case quit
    }

    /// `launching`: a box starts right after, with or without the key.
    static func run(
        _ ask: Ask, environment: SecretsEnvironment, launching: Bool = true, steps: inout InkSteps, seams: Seams
    ) -> End {
        let ink = steps.ink
        steps.margin = "  "
        steps.line()
        let article = "AEIOU".contains(ask.shortName.first ?? "x") ? "an" : "a"
        steps.line("  \(ask.name) needs \(article) \(KeysBoard.field(ask.shortName)) key. You do this once.")
        steps.line()
        var stamp = seams.clipboard.stamp()
        // Copied before rv asked, and it says whose it is: nothing to open.
        var ready: FoundKeyValue?
        if case .value(let value) = seams.clipboard.read(), case .take = verdict(value, pasted: false, ask) { ready = value }
        var words = "Copy the key, or paste it here"
        if ready == nil, let service = ask.service, let page = service.page {
            if let url = service.url(), seams.open(url) {
                steps.line("  " + ink.detail("Opened " + page))
            } else {
                steps.line("  Make one at " + ink.command(page))
            }
            words = "Copy the key there, or paste it here"
        }
        let wait = KeyWait(
            clipboard: seams.clipboard, next: seams.next, words: words,
            under: "esc to stop" + (ask.note.map { " · " + $0 } ?? ""))
        while true {
            var found = ready
            ready = nil
            if found == nil {
                switch wait.run(&steps, stamp: stamp, look: { value, pasted in
                    let verdict = verdict(value, pasted: pasted, ask)
                    if case .take = verdict { found = value }
                    return verdict
                }) {
                case .taken: break
                case .quit:
                    steps.abandon()
                    return .quit
                case .left, .tooLong: return without(ask, why: "No key yet.", launching: launching, steps: &steps)
                }
            }
            guard let value = found else { return without(ask, why: "No key yet.", launching: launching, steps: &steps) }
            stamp = seams.clipboard.stamp()
            guard let provider = ask.provider(value.bytes) else {
                return without(ask, why: "rv's provider catalog did not load.", launching: launching, steps: &steps)
            }
            let service = KeyBook.service(named: provider.secretName)
            let title = KeysBoard.field(ask.service?.title ?? service.title)
            steps.finish { _ in KeyAnswer.arrived(("AEIOU".contains(title.first ?? "x") ? "an " : "a ") + title + " key", value) }

            var answer = KeyAnswer(check: nil, who: KeysBoard.field(service.answersAs))
            // The key is sent only to the site its login is pinned to.
            if let probe = KeyShapes.provider(service).probe, URL(string: provider.upstream)?.host?.lowercased() == probe.host.lowercased() {
                steps.begin("Asking \(answer.who)")
                answer.check = seams.checker.check(probe, value)
            }
            if case .rejected? = answer.check {
                steps.finish { _ in .plain("  \(ink.warn(KeysBoard.triangle)) \(answer.who) turned it down. Copy another") }
                continue
            }
            steps.finish { answer.line($0, ink: ink) }
            steps.begin("Keeping it")
            switch ask.store(value.bytes, origin: "pasted", environment: environment) {
            case .failure(let failure):
                return without(ask, why: "Not kept: \(failure.message).", launching: launching, steps: &steps)
            case .success(let name):
                KeyFacts.answered(name, answer.fact, environment.configDirectory, now: environment.now())
                let wiped = seams.clipboard.wipe(value)
                steps.finish { _ in .done("In \(SecretsPlace.store)" + (wiped ? ", clipboard wiped" : "")) }
                if case .offline? = answer.check { steps.line("  " + ink.detail("rv checks it on its first call.")) }
                return .kept(name)
            }
        }
    }

    /// What a value is to this agent. A copied one must say whose it is; a
    /// pasted one was meant for this, so its provider settles it.
    static func verdict(_ value: FoundKeyValue, pasted: Bool, _ ask: Ask) -> KeyWait.Verdict {
        let text = String(decoding: value.bytes, as: UTF8.self)
        let known = KeyShapes.recognise(text)
        let wants = ask.service.map { [$0.id] } ?? ["openai", "anthropic"]
        if let known, wants.contains(known.provider.id) == false {
            return .keepWaiting("That's \(known.phrase). Still waiting for \(ask.service == nil ? "one of those" : MCPAddServerText.possessive(ask.shortName))")
        }
        guard ask.recipe.acceptedValue(text) == text else {
            return .keepWaiting(pasted ? "That doesn't look like \(MCPAddServerText.possessive(ask.shortName)) key" : nil)
        }
        let marked = wants.allSatisfy(KeyShapes.marked.contains)
        return pasted || known != nil || (marked == false && KeyShapes.looksLikeAKey(text)) ? .take : .keepWaiting(nil)
    }

    private static func without(_ ask: Ask, why: String, launching: Bool, steps: inout InkSteps) -> End {
        let ink = steps.ink
        steps.finish { _ in .plain("  \(ink.warn(KeysBoard.triangle)) \(why)" + (launching ? " The box starts without one." : " Nothing changed.")) }
        steps.line("    " + ink.hint("When you have it:", command: "rv auth \(ask.agent) login" + (ask.agent == "codex" ? " --api-key" : "")))
        return .without
    }

    /// At this terminal; its lines go to stderr with the launch's others.
    /// The name the key is kept under, or nil when there is none.
    static func live(_ ask: Ask, environment: SecretsEnvironment, launching: Bool = true) -> String? {
        let variables = CLIProcess.environment()
        var steps = InkSteps.stderr(palette: BoxInk.palette(isTerminal: isatty(STDERR_FILENO) == 1, environment: variables), environment: variables)
        let end = run(
            ask, environment: environment, launching: launching, steps: &steps,
            seams: Seams(
                clipboard: .current(environment: variables), open: { MCPConnect.open($0); return true }, checker: .live, next: KeyWait.live()))
        switch end {
        case .kept(let name): return name
        case .without: return nil
        case .quit:
            // The terminal is back to how it was, so this ends rv as Ctrl-C does.
            raise(SIGINT)
            return nil
        }
    }
}
