import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVPolicy
import RVMCP
import RVSecrets
import RVTheme

/// `rv keys add`, `rv keys add stripe` and `rv keys rotate stripe` at a
/// terminal, as the approved page draws them
/// (https://claude.ai/artifact/8BPVYxVbq3LwJcGBQSe4oE, 22 Dec 2026): copy
/// the key, and rv says whose it is, asks the provider, keeps it and wipes
/// the clipboard. With no key copied yet it opens the page where one is
/// made and waits for a copy or a paste. A key rv can't place gets three
/// short questions. Touch ID only when a kept key is replaced.
enum KeyAddRun {
    struct Request: Sendable, Equatable {
        /// `stripe`, `STRIPE_SECRET_KEY`, `acme`, or nothing: the key says.
        var word: String?
        var rotate = false
    }

    struct Seams: Sendable {
        var clipboard: KeepClipboard
        /// Opens a page in the browser. False when it could not.
        var open: @Sendable (URL) -> Bool
        var checker: KeyChecker
        /// The owner check: the owner's approval, or it throws.
        var confirm: @Sendable (String) async throws -> OwnerApproval
        var ask: @Sendable (InkChoice) -> Int
        var field: @Sendable (InkField) -> String?
        /// What came in while rv waits for a key.
        var next: @Sendable () -> KeyArrival
        /// Folders with a box open now.
        var boxes: @Sendable () -> [String] = { [] }

        static func live(_ home: HomeDirectory) -> Seams {
            Seams(
                clipboard: .current(environment: CLIProcess.environment()), open: { MCPConnect.open($0); return true },
                checker: .live, confirm: { try await OwnerConfirmation.check($0) }, ask: { $0.ask() }, field: { $0.ask() },
                next: KeyWait.live(), boxes: { MCPAddServerRun.openBoxes(home) })
        }
    }

    /// A copied value and where it goes; or the run ended, and how.
    enum Copied {
        case key(FoundKeyValue, Target)
        case ended(Int32)
    }

    static func run(
        _ request: Request, secrets: SecretsEnvironment, directory: URL, home: URL, steps: inout InkSteps, seams: Seams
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
            guard let found = named(word, request, kept: kept.secrets, ink: ink, ask: seams.ask) else {
                return stop(&steps, "rv can't make a name out of \(ink.name(KeysBoard.field(word)))", next: ("Name it yourself:", "rv keys add MY_API_KEY"))
            }
            wanted = found
        }
        if request.rotate, let service = wanted?.service, KeysWordsRun.kept(service.id, in: kept.secrets) == nil,
            wanted?.name.map({ name in kept.secrets.contains { $0.name == name } }) != true
        {
            return stop(&steps, "rv keeps no \(KeysBoard.field(service.title)) key yet", next: ("Add it:", "rv keys add \(KeysBoard.typed(service))"))
        }

        var value: FoundKeyValue
        var target: Target
        /// An AWS key's ID, whose ending tells it apart; its value is both halves.
        var ending: String?
        switch copied(request, wanted: wanted, kept: kept.secrets, secrets: secrets, steps: &steps, seams: seams) {
        case .ended(let code): return code
        case .key(let found, let place): (value, target) = (found, place)
        }
        var onClipboard = value
        if target.service.id == KeyAddAWS.service {
            guard let secret = KeyAddAWS.secret(for: value, steps: &steps, clipboard: seams.clipboard, next: seams.next),
                let both = KeyAddAWS.Halves(id: value.text, secret: secret.text).value
            else { return 1 }
            ending = KeyFacts.ending(value.bytes)
            value = both
            onClipboard = secret
        }
        // A key with no site of its own is asked about before it is kept.
        if target.needsSite {
            let placed = target.service.id == KeyAddAWS.service
                ? KeyAddAWS.place(target, ink: ink, field: seams.field, ask: seams.ask)
                : KeyAddQuestions.place(target, kept: kept.secrets, ink: ink, field: seams.field, ask: seams.ask)
            guard let placed else { return nothingKept(&steps) }
            target = placed
            steps.line()
        }
        let answer = await asked(target, value, kept: kept, steps: &steps, checker: seams.checker)
        if case .rejected? = answer.check, keepAnyway(target, answer, steps: &steps, ask: seams.ask) == false { return 1 }

        // A new key asks nobody, as `rv secrets set` does; replacing one
        // rv keeps needs the owner.
        var authority = ChangeAuthority.unasked(.keyCommand)
        if target.replaces {
            let title = KeysBoard.field(target.service.title)
            if request.rotate == false {
                let which = target.isLive ? "live \(title)" : title
                guard seams.ask(InkChoice(ink: ink, question: "Replace the \(which) key rv keeps?", answers: ["Yes", "no"])) == 0 else {
                    steps.line("  " + ink.detail("Nothing changed."))
                    return 0
                }
            }
            guard let approval = await KeyOwnerSteps.touch("replace your \(title) key", steps: &steps, confirm: seams.confirm) else {
                return OwnerConfirmation.refusalExitCode
            }
            authority = .owner(approval)
        }
        steps.begin("Keeping it")
        let stored = SecretsRun.set(
            name: target.name, value: value.bytes, definition: target.definition, agents: target.agents,
            description: target.replaces ? nil : "kept by rv keys add", environment: secrets, by: authority)
        if case .failure(let failure) = stored {
            steps.finish { _ in .stopped("Not kept: \(failure.message)") }
            return 1
        }
        if let ending { KeyFacts.update(secrets.configDirectory) { $0.items[target.name]?.ending = ending } }
        KeyFacts.answered(target.name, answer.fact, secrets.configDirectory, now: secrets.now())
        if target.service.id == "github" { BoxGitHubPickup.clearDeclined(configDirectory: secrets.configDirectory) }
        if target.replaces { swapped(target.name, kept: kept.secrets, configDirectory: secrets.configDirectory) }
        let wiped = seams.clipboard.wipe(onClipboard)
        let own = KeyBook.find(target.service.id) == nil
        let place = target.replaces ? "Swapped in \(SecretsPlace.store)" : "In \(SecretsPlace.store)" + (own ? " as \(target.name)" : "")
        steps.finish { _ in .done(place + (wiped ? ", clipboard wiped" : "")) }
        // rv never could have asked about a key of its owner's own naming.
        if own { steps.finish { answer.line($0, ink: ink) } }
        if case .offline? = answer.check { steps.line("  " + ink.detail("rv checks it on its first call.")) }
        for line in after(target, secrets: secrets, directory: directory, home: home, boxes: seams.boxes(), ink: ink) {
            steps.line(line)
        }
        return 0
    }

    /// At this terminal, with the real clipboard, browser and Touch ID.
    static func live(_ request: Request, home: HomeDirectory) async -> Int32 {
        let ctx = CommandContext.current(command: "keys add", json: false, robot: false, plain: false, noColor: false)
        var steps = ProtectScreen(ctx: ctx).steps()
        return await run(
            request, secrets: .live(home: home),
            directory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true),
            home: URL(fileURLWithPath: home.rawValue, isDirectory: true), steps: &steps, seams: .live(home))
    }

    /// `✕ why`, and the way on.
    private static func stop(_ steps: inout InkSteps, _ why: String, next: (String, String)? = nil) -> Int32 {
        steps.line("  \(steps.ink.stopped) \(why)")
        if let next { steps.line("    " + steps.ink.hint(next.0, command: next.1)) }
        return 1
    }

    private static func nothingKept(_ steps: inout InkSteps) -> Int32 {
        steps.line("  " + steps.ink.detail("Nothing kept. It is still on your clipboard."))
        return 1
    }

    /// The service or name `word` means. A near miss is asked about; a word
    /// rv has never heard of is a service of the person's own.
    private static func named(
        _ word: String, _ request: Request, kept: [SecretDefinition], ink: Ink, ask: (InkChoice) -> Int
    ) -> (service: KeyService, name: String?)? {
        if let found = place(word, kept: kept) { return found }
        if let meant = KeyTypo.settle(word, kept: kept, gate: .open, ink: ink, ask: ask) { return place(meant, kept: kept) }
        return KeyBook.name(for: word).map { (KeyBook.service(named: $0), $0) }
    }

    // MARK: The copy

    private static func copied(
        _ request: Request, wanted: (service: KeyService, name: String?)?, kept: [SecretDefinition], secrets: SecretsEnvironment,
        steps: inout InkSteps, seams: Seams
    ) -> Copied {
        let ink = steps.ink
        let facts = KeyFacts.load(secrets.configDirectory)
        /// The kept key that is this very value, if there is one.
        func same(_ value: FoundKeyValue) -> SecretDefinition? {
            let id = switch look(value.text, wanted: wanted, kept: kept) {
            case .take(let target): target.service.id as String?
            case .unknown: nil as String?
            case .other, .nothing: "" as String?
            }
            let mine = kept.filter { id == nil || KeyBook.service(named: $0.name).id == id }
            return facts.holder(of: value.bytes, among: mine, resolver: secrets.resolver)
        }
        let stamp = seams.clipboard.stamp()
        if case .value(let value) = seams.clipboard.read() {
            if let holder = same(value) {
                // A swap waits for the new one; the old one is still copied.
                if request.rotate == false { return already(KeyBook.service(named: holder.name), value, &steps, seams) }
            } else {
                switch look(value.text, wanted: wanted, kept: kept) {
                case .take(let target):
                    // With no mark of its own, a copied word may be anything: ask.
                    let page = target.service.pageHost.map { "open \($0)" } ?? "copy it now"
                    if target.recognised != nil || wanted?.name != nil
                        || seams.ask(InkChoice(ink: ink, question: "Use what you copied as your \(target.service.title) key?", answers: ["Yes", page])) == 0
                    {
                        steps.begin("Reading what you copied")
                        steps.finish { _ in KeyAnswer.arrived(shown(target), value) }
                        return .key(value, target)
                    }
                case .unknown: return unknown(value, kept: kept, steps: &steps, seams: seams)
                case .other, .nothing: break
                }
            }
        }

        let title = wanted.map { KeysBoard.field($0.service.title) }
        var words = "Copy \(title.map { "your \($0)" } ?? "a") key, or paste it here"
        if let service = wanted?.service, let page = service.page {
            if let url = service.url(), seams.open(url) {
                steps.line("  " + ink.detail("Opened " + page))
            } else {
                steps.line("  Make one at " + ink.command(page))
            }
            words = "Copy the \(request.rotate ? "new " : "")key there, or paste it here"
        }
        /// What ended the wait: a key and its place, one rv keeps already,
        /// or one it can't tell.
        enum Found { case key(Target), kept(KeyService), unknown }
        var found: (value: FoundKeyValue, what: Found)?
        let wait = KeyWait(clipboard: seams.clipboard, next: seams.next, words: words, under: "esc to stop")
        let end = wait.run(&steps, stamp: stamp) { value, _ in
            if let holder = same(value) {
                if request.rotate { return .keepWaiting("That's the key rv has now. Still waiting for the new one") }
                found = (value, .kept(KeyBook.service(named: holder.name)))
                return .take
            }
            switch look(value.text, wanted: wanted, kept: kept) {
            case .take(let target):
                found = (value, .key(target))
                return .take
            case .unknown:
                found = (value, .unknown)
                return .take
            case .other(let phrase) where wanted?.service.id == KeyAddAWS.service: return .keepWaiting("That's \(phrase)")
            case .other(let phrase):
                return .keepWaiting("That's \(phrase). Still waiting for \(MCPAddServerText.possessive(title ?? "a service"))")
            case .nothing:
                guard KeyShapes.looksLikeAKey(value.text), let title, let name = wanted?.service.usualName else { return .keepWaiting(nil) }
                return .keepWaiting(
                    "That doesn't look like \(MCPAddServerText.possessive(title)) key. Still waiting\n    "
                        + ink.hint("If it is:", command: "rv keys add \(name)"))
            }
        }
        switch (end, found) {
        case (.taken(let pasted), let found?):
            switch found.what {
            case .key(let target):
                let phrase = shown(target)
                steps.finish { _ in
                    request.rotate
                        ? .done("You \(pasted ? "pasted" : "copied") a new \(phrase.split(separator: " ").dropFirst().joined(separator: " "))")
                        : KeyAnswer.arrived(phrase, found.value)
                }
                return .key(found.value, target)
            case .unknown: return unknown(found.value, kept: kept, steps: &steps, seams: seams)
            case .kept(let service): return already(service, found.value, &steps, seams)
            }
        default:
            steps.finish { _ in .stopped("No key yet. Nothing changed.") }
            let word = wanted.map { " \(KeysBoard.typed($0.service))" } ?? ""
            steps.line("    " + ink.hint("When you have it:", command: "rv keys \(request.rotate ? "rotate" : "add")\(word)"))
            return .ended(end == .quit ? 130 : 1)
        }
    }

    private static func shown(_ target: Target) -> String {
        KeyBook.find(target.service.id) == nil ? "a \(KeysBoard.field(target.service.title)) key" : target.phrase
    }

    /// `✓ rv already keeps this Stripe key`: nothing to do, so no Touch ID.
    private static func already(
        _ service: KeyService, _ value: FoundKeyValue, _ steps: inout InkSteps, _ seams: Seams
    ) -> Copied {
        let wiped = seams.clipboard.wipe(value)
        steps.finish { _ in .done("rv already keeps this \(KeysBoard.field(service.title)) key") }
        steps.line("  " + steps.ink.detail("Nothing changed." + (wiped ? " Clipboard wiped." : "")))
        return .ended(0)
    }

    /// `A key ending 7c5b  rv can't tell whose`, and the question. The
    /// answer may be a service rv knows after all.
    private static func unknown(
        _ value: FoundKeyValue, kept: [SecretDefinition], steps: inout InkSteps, seams: Seams
    ) -> Copied {
        let ending = KeyFacts.ending(value.bytes).map { " ending \($0)" } ?? ""
        steps.finish { _ in .done("A key\(ending)", detail: " rv can't tell whose") }
        steps.line()
        guard let (service, name) = KeyAddQuestions.whose(ink: steps.ink, field: seams.field) else { return .ended(nothingKept(&steps)) }
        let target = target(value.text, service: service, named: name, kept: kept)
        if target.needsSite == false { steps.line() }
        return .key(value, target)
    }

    // MARK: The provider

    /// Asks the provider, only at the site the key will be sent to.
    private static func asked(
        _ target: Target, _ value: FoundKeyValue, kept: SecretsConfiguration, steps: inout InkSteps, checker: KeyChecker
    ) async -> KeyAnswer {
        let site: String? = if let definition = target.definition {
            KeepCore.upstreamHost(definition)
        } else {
            kept.secret(named: target.name).flatMap { KeepPlan.sendsTo($0.delivery) }
        }
        let ink = steps.ink
        var answer = KeyAnswer(check: nil, who: KeysBoard.field(target.service.answersAs))
        guard let probe = KeyShapes.provider(target.service).probe, site?.lowercased() == probe.host.lowercased() else {
            // A key of the owner's own naming says so after it is kept.
            if KeyBook.find(target.service.id) != nil { steps.finish { answer.line($0, ink: ink) } }
            return answer
        }
        steps.begin("Asking \(answer.who)")
        answer.check = await KeyAnswer.asking(probe, value, checker: checker)
        if case .rejected? = answer.check, KeyShapes.rejectionIsFinal(KeyShapes.provider(target.service)) {
            steps.finish { _ in .stopped("\(answer.who) turned it down. Nothing kept.") }
        } else {
            steps.finish { answer.line($0, ink: ink) }
        }
        return answer
    }

    /// Some providers turn down a key that is only narrow, so its owner says.
    private static func keepAnyway(_ target: Target, _ answer: KeyAnswer, steps: inout InkSteps, ask: (InkChoice) -> Int) -> Bool {
        guard KeyShapes.rejectionIsFinal(KeyShapes.provider(target.service)) == false else { return false }
        let keep = ask(InkChoice(ink: steps.ink, question: "Keep it anyway?", answers: ["Yes", "no"])) == 0
        if keep == false { steps.line("  " + steps.ink.detail("Nothing kept.")) }
        return keep
    }
}
