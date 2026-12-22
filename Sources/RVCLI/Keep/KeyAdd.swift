import Foundation
import RVDomain
import RVIsolation
import RVPolicy
import RVMCP
import RVTheme

/// `rv keys add`, `rv keys add stripe` and `rv keys rotate stripe` at a
/// terminal, as the approved page draws them
/// (https://claude.ai/artifact/UeGJDUCmqLLnzjQyDwHkMu, 21 Dec 2026): copy
/// the key, and rv says whose it is, asks the provider, keeps it and wipes
/// the clipboard. With no key copied yet it opens the page where one is
/// made and waits for the copy. Touch ID only when a kept key is replaced.
enum KeyAddRun {
    struct Request: Sendable, Equatable {
        /// `stripe`, `STRIPE_SECRET_KEY`, or nothing: the key says.
        var word: String?
        var rotate = false
    }

    struct Seams: Sendable {
        var clipboard: KeepClipboard
        /// Opens a page in the browser. False when it could not.
        var open: @Sendable (URL) -> Bool
        var checker: KeyChecker
        /// nil when the owner approved `summary`; else why not.
        var owner: KeepOwnerCheck
        var ask: @Sendable (InkChoice) -> Int
        /// Waits a moment before the clipboard is looked at again. False
        /// when rv has waited long enough.
        var pause: @Sendable () async -> Bool
        /// Folders with a box open now.
        var boxes: @Sendable () -> [String] = { [] }
    }

    /// Where a kept key goes: its name, and what agents may do with it.
    struct Target: Equatable {
        var service: KeyService
        var name: String
        /// Nil when the name is kept already: only its value changes.
        var definition: SecretsRun.Definition?
        var agents: [String] = []
        var recognised: RecognisedKey?
        var isLive: Bool { KeyPair.isLive(name) }
        var replaces: Bool { definition == nil }
        /// `a Stripe test key`.
        var phrase: String {
            if let recognised { return recognised.phrase }
            let title = service.title
            return ("AEIOU".contains(title.first ?? "x") ? "an " : "a ") + title + " key"
        }
    }

    /// What the word names: a service, and the exact name when one was typed.
    static func place(_ word: String) -> (service: KeyService, name: String?)? {
        if let service = KeyBook.find(word) {
            let name = service.names.first { $0.lowercased() == word.lowercased() }
            return (service, name)
        }
        guard SecretsConfiguration.isVariableName(word), word == word.uppercased() else { return nil }
        return (KeyBook.service(named: word), word)
    }

    /// The gateway a new key for `service` gets: rv's own least-privilege
    /// one, else the provider's site from the catalog, read only.
    static func gateway(_ service: KeyService, name: String) -> KnownSecretDefaults.Gateway? {
        for name in [KeyPair.base(name), service.usualName] {
            if let known = KnownSecretDefaults.boxGateway(for: name) { return known }
            guard case .success(let catalog) = ProviderCatalog.shipped, let found = catalog.credential(for: name) else { continue }
            return KnownSecretDefaults.Gateway(
                upstream: found.endpoint.upstream.absoluteString, baseURLEnv: found.credential.baseURLEnv,
                placeholderPrefix: found.credential.placeholderPrefix,
                allow: found.endpoint.allow.isEmpty ? [.preset(.readOnly)] : found.endpoint.allow,
                alsoBaseURLEnvs: [])
        }
        return nil
    }

    static func target(_ value: String, service: KeyService, named: String?, kept: [SecretDefinition]) -> Target {
        let recognised = KeyShapes.recognise(value)
        // The names this service is kept under, the ones that own their value first.
        let mine = kept.filter { KeyBook.service(named: $0.name).id == service.id && KeyPair.isLive($0.name) == false }
        let owning = mine.first { $0.source == .keychain(service: SecretKeychain.service, account: $0.name) }
        let base = named ?? owning?.name ?? service.usualName
        // A live key never takes the place of the one agents use.
        let live = KeyPair.isLive(base) == false && KeyPair.saysLive(value) == true && named == nil
        let name = live ? KeyPair.live(base) : base
        guard kept.contains(where: { $0.name == name }) == false else {
            return Target(service: service, name: name, definition: nil, recognised: recognised)
        }
        guard let gateway = gateway(service, name: name) else {
            // rv can't say where this key may go, so no agent is given it.
            return Target(service: service, name: name, definition: .environment, agents: [ownerOnly], recognised: recognised)
        }
        var only = gateway
        // Each key needs an address variable of its own.
        let taken = kept.contains { if case .gateway(let binding) = $0.delivery { binding.baseURLEnv == gateway.baseURLEnv } else { false } }
        if live || taken { only.baseURLEnv = "\(name)_BASE_URL" }
        return Target(
            service: service, name: name, definition: KeepPlan.definition(only), agents: live ? [ownerOnly] : [],
            recognised: recognised)
    }

    /// The agent list of a key only the person uses. An empty list would
    /// mean every agent.
    static let ownerOnly = "owner"

    // MARK: Run

    static func run(
        _ request: Request, secrets: SecretsEnvironment, directory: URL, home: URL, steps: inout InkSteps, width: Int, seams: Seams
    ) async -> Int32 {
        let ink = steps.ink
        let kept: SecretsConfiguration
        switch SecretsRun.configuration(secrets) {
        case .failure(let failure): return stop(&steps, failure.message)
        case .success(let loaded): kept = loaded
        }
        steps.margin = "  "
        steps.line()
        var wanted: (service: KeyService, name: String?)?
        if let word = request.word {
            guard let found = place(word) else {
                return stop(&steps, "rv doesn't know \(ink.name(KeysBoard.field(word)))", next: ("Name it yourself:", "rv keys add MY_API_KEY"))
            }
            wanted = found
        }
        if request.rotate, let service = wanted?.service, KeysWordsRun.kept(service.id, in: kept.secrets) == nil,
            wanted?.name.map({ name in kept.secrets.contains { $0.name == name } }) != true
        {
            return stop(&steps, "rv keeps no \(KeysBoard.field(service.title)) key yet", next: ("Add it:", "rv keys add \(KeysBoard.typed(service))"))
        }

        guard let (value, target) = await copied(request, wanted: wanted, kept: kept.secrets, steps: &steps, seams: seams) else { return 1 }
        guard await check(target, value, kept: kept, steps: &steps, seams: seams) else { return 1 }

        if target.replaces {
            let title = KeysBoard.field(target.service.title)
            if request.rotate == false {
                let which = target.isLive ? "live \(title)" : title
                guard seams.ask(InkChoice(ink: ink, question: "Replace the \(which) key rv keeps?", answers: ["Yes", "no"])) == 0 else {
                    steps.line("  " + ink.detail("Nothing changed."))
                    return 0
                }
            }
            steps.begin("Waiting for Touch ID")
            if await seams.owner.confirm(KeepOwnerCheck.replaceSummary(target.name)) != nil {
                steps.finish { _ in .stopped("Not approved. Nothing changed.") }
                return OwnerConfirmation.refusalExitCode
            }
        } else {
            steps.begin("Keeping it")
        }
        let stored = SecretsRun.set(
            name: target.name, value: value.bytes, definition: target.definition, agents: target.agents,
            description: target.replaces ? nil : "kept by rv keys add", environment: secrets)
        if case .failure(let failure) = stored {
            steps.finish { _ in .stopped("Not kept: \(failure.message)") }
            return 1
        }
        if target.replaces { swapped(target.name, kept: kept.secrets, configDirectory: secrets.configDirectory) }
        let wiped = seams.clipboard.wipe(value)
        steps.finish { _ in
            .done(target.replaces ? "Touch ID, swapped in Keychain" : wiped ? "In Keychain, clipboard wiped" : "In Keychain",
                detail: target.replaces && wiped ? " clipboard wiped" : nil)
        }
        for line in after(request, target, secrets: secrets, directory: directory, home: home, boxes: seams.boxes(), ink: ink) {
            steps.line(line)
        }
        return 0
    }

    /// At this terminal, with the real clipboard, browser and Touch ID.
    static func live(_ request: Request, home: HomeDirectory) async -> Int32 {
        let ctx = CommandContext.current(command: "keys add", json: false, robot: false, plain: false, noColor: false)
        let screen = ProtectScreen(ctx: ctx)
        var steps = screen.steps()
        let deadline = Date().addingTimeInterval(waitLimit)
        return await run(
            request, secrets: .live(home: home),
            directory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true),
            home: URL(fileURLWithPath: home.rawValue, isDirectory: true), steps: &steps, width: screen.width,
            seams: Seams(
                clipboard: .current(environment: CLIProcess.environment()), open: { MCPConnect.open($0); return true }, checker: .live,
                owner: .live, ask: { $0.ask() },
                pause: {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    return Date() < deadline
                },
                boxes: { MCPAddServerRun.openBoxes(home) }))
    }

    /// How long rv waits for a key to be copied.
    static let waitLimit: TimeInterval = 10 * 60

    /// `✕ why`, and the way on.
    private static func stop(_ steps: inout InkSteps, _ why: String, next: (String, String)? = nil) -> Int32 {
        steps.line("  \(steps.ink.stopped) \(why)")
        if let next { steps.line("    " + steps.ink.hint(next.0, command: next.1)) }
        return 1
    }

    // MARK: The copy

    enum Look: Equatable {
        case take(Target)
        /// Another service's key, or not this service's shape.
        case other(String)
        case nothing
    }

    /// What a clipboard's text is to this run.
    static func look(_ text: String, wanted: (service: KeyService, name: String?)?, kept: [SecretDefinition]) -> Look {
        let recognised = KeyShapes.recognise(text)
        guard let wanted else {
            guard let recognised, let service = KeyBook.services.first(where: { $0.id == recognised.provider.id }) else { return .nothing }
            return .take(target(text, service: service, named: nil, kept: kept))
        }
        // A name the person typed takes any value that can be a key.
        if let name = wanted.name, KeyScan.isRealValue(text) || KeyShapes.looksLikeAKey(text) {
            if let recognised, KeyShapes.marked.contains(wanted.service.id), recognised.provider.id != wanted.service.id {
                return .other(recognised.phrase)
            }
            return .take(target(text, service: wanted.service, named: name, kept: kept))
        }
        if let recognised {
            return recognised.provider.id == wanted.service.id
                ? .take(target(text, service: wanted.service, named: nil, kept: kept)) : .other(recognised.phrase)
        }
        guard KeyShapes.marked.contains(wanted.service.id) == false, KeyShapes.looksLikeAKey(text) else { return .nothing }
        return .take(target(text, service: wanted.service, named: nil, kept: kept))
    }

    private static func copied(
        _ request: Request, wanted: (service: KeyService, name: String?)?, kept: [SecretDefinition], steps: inout InkSteps, seams: Seams
    ) async -> (FoundKeyValue, Target)? {
        let ink = steps.ink
        func text(_ value: FoundKeyValue) -> String { String(decoding: value.bytes, as: UTF8.self) }
        var stamp = seams.clipboard.stamp()
        // A swap needs a new key, so what is on the clipboard now may be the old one.
        switch seams.clipboard.read() {
        case .unavailable(let why):
            _ = stop(&steps, "rv can't read the clipboard: \(why)", next: ("From a file:", "rv keys add NAME < key.txt"))
            return nil
        case .value(let value):
            guard case .take(let target) = look(text(value), wanted: wanted, kept: kept) else { break }
            // With no mark of its own, a copied word may be anything: ask.
            if target.recognised != nil || wanted?.name != nil {
                steps.finish { _ in .done(capital(target.phrase)) }
                return (value, target)
            }
            let page = target.service.pageHost.map { "open \($0)" } ?? "copy it now"
            if seams.ask(InkChoice(ink: ink, question: "Use what you copied as your \(target.service.title) key?", answers: ["Yes", page])) == 0 {
                steps.finish { _ in .done(capital(target.phrase)) }
                return (value, target)
            }
        case .empty: break
        }
        guard let service = wanted?.service else {
            _ = stop(&steps, "The clipboard has no key rv knows", next: ("Say whose it is:", "rv keys add stripe"))
            return nil
        }
        let title = KeysBoard.field(service.title)
        if let url = service.url(), seams.open(url) {
            steps.line("  " + ink.detail("Opened " + (service.page ?? "")))
        } else if let page = service.page {
            steps.line("  Make one at " + ink.command(page))
        } else {
            steps.line("  Copy your \(title) key.")
        }
        steps.begin("Waiting for you to copy it")
        while await seams.pause() {
            let now = seams.clipboard.stamp()
            guard now != stamp else { continue }
            stamp = now
            guard case .value(let value) = seams.clipboard.read() else { continue }
            switch look(text(value), wanted: wanted, kept: kept) {
            case .take(let target):
                let new = request.rotate ? target.phrase.replacingOccurrences(of: "^an? ", with: "a new ", options: .regularExpression) : target.phrase
                steps.finish { _ in .done("You copied \(new)") }
                return (value, target)
            case .other(let phrase):
                steps.finish { _ in .watched("That's \(phrase). Still waiting for \(title)'s") }
                steps.begin("Waiting for you to copy it")
            case .nothing:
                guard KeyShapes.looksLikeAKey(text(value)) else { continue }
                steps.finish { _ in .watched("That doesn't look like \(MCPAddServerText.possessive(title)) key. Still waiting") }
                steps.line("    " + ink.hint("If it is:", command: "rv keys add \(service.usualName)"))
                steps.begin("Waiting for you to copy it")
            }
        }
        steps.finish { _ in .stopped("No key yet. Nothing changed.") }
        steps.line("    " + ink.hint("When you have it:", command: "rv keys \(request.rotate ? "rotate" : "add") \(KeysBoard.typed(service))"))
        return nil
    }

    private static func capital(_ text: String) -> String { text.prefix(1).uppercased() + text.dropFirst() }

    // MARK: The provider

    /// Asks the provider, only at the site the key will be sent to. False
    /// when the key is not to be kept.
    private static func check(
        _ target: Target, _ value: FoundKeyValue, kept: SecretsConfiguration, steps: inout InkSteps, seams: Seams
    ) async -> Bool {
        let provider = KeyShapes.provider(target.service)
        let site: String? = if let definition = target.definition {
            KeepCore.upstreamHost(definition)
        } else {
            kept.secret(named: target.name).flatMap { KeepPlan.sendsTo($0.delivery) }
        }
        guard let probe = provider.probe, site?.lowercased() == probe.host.lowercased() else { return true }
        let who = KeysBoard.field(provider.displayName)
        steps.begin("Asking \(who)")
        let answer = await withCheckedContinuation { done in
            // A blocking call, so off the cooperative pool.
            Thread.detachNewThread { done.resume(returning: seams.checker.check(probe, value)) }
        }
        switch answer {
        case .works:
            steps.finish { .done("\(who) says it works", detail: Ink.worthTiming($0)) }
            return true
        case .limited:
            steps.finish { .done("\(who) knows it; it can do some things only", detail: Ink.worthTiming($0)) }
            return true
        case .offline, .unsure:
            steps.finish { _ in .watched(answer == .offline ? "rv couldn't reach \(who), so it isn't checked" : "\(who) didn't say if it works") }
            return true
        case .rejected:
            guard KeyShapes.rejectionIsFinal(provider) else {
                steps.finish { _ in .watched("\(who) turned it down") }
                let keep = seams.ask(InkChoice(ink: steps.ink, question: "Keep it anyway?", answers: ["Yes", "no"])) == 0
                if keep == false { steps.line("  " + steps.ink.detail("Nothing kept.")) }
                return keep
            }
            steps.finish { _ in .stopped("\(who) turned it down. Nothing kept.") }
            return false
        }
    }

    // MARK: After

    /// Every name that reads the same stored value starts from the new one.
    private static func swapped(_ name: String, kept: [SecretDefinition], configDirectory: URL) {
        guard let source = kept.first(where: { $0.name == name })?.source else { return }
        for secret in kept where secret.source == source { KeySwaps.note(secret.name, configDirectory: configDirectory) }
        // A project on the live key is served it under the plain name.
        if KeyPair.isLive(name) { KeySwaps.note(KeyPair.base(name), configDirectory: configDirectory) }
    }

    /// Who has it now, or what the swap reached.
    private static func after(
        _ request: Request, _ target: Target, secrets: SecretsEnvironment, directory: URL, home: URL, boxes: [String], ink: Ink
    ) -> [String] {
        let base = KeyPair.base(target.name)
        let projects = KeyProjects.load(secrets.configDirectory) ?? KeyProjects()
        let title = KeysBoard.field(target.service.title)
        let typed = KeysBoard.typed(target.service)
        if target.replaces {
            let paths = projects.paths(using: [base])
            let inBoxes = boxes.filter(paths.contains).count
            var parts: [String] = []
            if paths.isEmpty == false { parts.append("\(paths.count) project\(paths.count == 1 ? "" : "s")") }
            if inBoxes > 0 { parts.append("\(inBoxes) running box\(inBoxes == 1 ? "" : "es")") }
            let one = paths.count + inBoxes == 1
            var lines = [""]
            lines.append("  \(ink.good(KeysBoard.dot)) " + (parts.isEmpty ? "Agents use it from their next call" : "\(parts.joined(separator: " and ")) use\(one ? "s" : "") it from the next call"))
            if request.rotate { lines.append("  " + ink.detail("Remember to delete the old key in \(title).")) }
            return lines
        }
        if target.isLive {
            return [
                "  " + ink.detail("Only you use a live key. For agents, inside the one project that needs it:"),
                "    \(ink.hintMark) \(ink.command("rv keys \(typed) live"))",
            ]
        }
        if target.agents == [ownerOnly] {
            return ["  " + ink.detail("Only you can use it: rv doesn't know where a \(title) key may go, so agents don't get it.")]
        }
        var lines: [String] = []
        let asked = projects.projects.values.flatMap(\.asks).filter { KeyBook.service(named: $0.name).id == target.service.id || $0.name == base }
        if asked.isEmpty == false {
            let who = MCPFixText.unique(asked.compactMap(\.agent).map(KeysBoard.field))
            lines.append("  \(ink.done) \(who.isEmpty ? "The agent that asked" : MCPAdoptText.spelledList(who)) \(who.count > 1 ? "have" : "has") it now  \(ink.detail("no restart"))")
            KeyProjects.update(secrets.configDirectory) { projects in
                for path in projects.projects.keys {
                    projects.projects[path]?.asks.removeAll { ask in asked.contains(ask) }
                }
            }
        }
        if case .found(let project) = ProjectKeys.find(from: directory, home: home), project.keys.contains(where: { $0.name == base }) {
            let kept = Set((try? SecretsRun.configuration(secrets).get().secrets.map(\.name)) ?? [])
            let missing = project.missing(kept)
            lines.append("  " + (missing.isEmpty
                ? "\(ink.done) \(KeysBoard.field(project.name)) has every key it lists"
                : ink.detail("\(KeysBoard.field(project.name)) still needs \(MCPAdoptText.spelledList(missing.map { KeysBoard.field(KeyBook.service(named: $0.name).title) }))")))
        }
        if lines.isEmpty { lines.append("  " + MCPGlance.hint("rv keys \(typed)", "what agents can do with it", ink)) }
        return lines
    }
}
