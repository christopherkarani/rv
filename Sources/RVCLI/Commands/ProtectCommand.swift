import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVPacks
import RVPresentation
import RVService
import RVTheme
import RVTUI

/// `rv protect`, the everyday door for packs and rules (G6; Vercel
/// reskin approved 18 Dec 2026, mockup
/// https://claude.ai/artifact/SWuCunYJVTBKNGmwj42E8V). Bare, it shows what
/// rv is protecting; `--all` lists every tool; a tool name turns its pack
/// on and proves it with a test stop through rvd; `off` turns it off with
/// the owner check; a sentence is a rule (`rv rule`), and the sentence
/// with `off` takes the rule back. Adding asks nobody, so an agent can add
/// protection before risky work; removing needs the owner at a terminal,
/// and the hook guard refuses it from an agent.
struct Protect: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: CommandVocabulary.Command.protect.rawValue,
        abstract: "See what's protected, protect a tool (redis, terraform...), or say a rule. Add off to remove."
    )

    @Argument(help: "A tool name, such as redis or terraform, then off to remove protection; or a rule in a sentence.")
    var words: [String] = []

    @Flag(name: .customLong("all"), help: "Every tool rv can protect, grouped by kind.")
    var all = false

    @Flag(name: .customLong("details"), help: "With a tool: every command it stops.")
    var details = false

    @Flag(name: .customLong("propose"), help: ArgumentHelp(
        "With off: send it to the owner as a proposal instead of asking now.", visibility: .hidden))
    var propose = false

    @OptionGroup
    var format: FormatFlags

    func run() async throws {
        let ctx = CommandContext.current(command: "protect", format: format)
        let screen = ProtectScreen(ctx: ctx)
        if words.isEmpty {
            let home = try ctx.requireHome()
            if all {
                try await screen.catalog(home: home)
            } else {
                try await screen.overview(home: home)
            }
            return
        }
        let request: ProtectRequest
        do {
            request = try ProtectRequest(words: words)
        } catch let refusal as ProtectRequest.Refusal {
            try CommandContext.fail(refusal.message)
        }
        let tools: ProtectTools
        do {
            tools = try ProtectTools.current(home: CLIProcess.home())
        } catch {
            try CommandContext.failError("the bundled packs cannot be read. Run rv doctor.")
        }
        // A sentence is a rule: read, tested and saved, only ever stricter;
        // with off, the owner takes it back. A known tool name always wins.
        let known: (String) -> Bool = { if case .found = tools.resolve($0) { true } else { false } }
        if let sentence = request.sentence(knownTool: known) {
            if request.off {
                try await ProtectRuleFlow.remove(sentence, screen: screen)
            } else {
                try await ProtectRuleFlow.add(sentence, screen: screen)
            }
            return
        }
        // A multi-word name (`docker compose`, `github actions`) must be a
        // name rv knows as written; anything else is two tools.
        if request.names.count > 1 {
            guard case .found = tools.resolve(request.tool) else {
                try CommandContext.fail(ProtectText.oneAtATime(request.names, off: request.off, ink: screen.ink))
            }
        }
        // One of the owner's packs that did not load: say why, change nothing.
        // Turning it off is still allowed (a stand-in may be stopping its commands).
        // A bundled tool's name always means the bundled pack.
        let named: PackID? = if case .found(let found) = tools.resolve(request.tool) { found.packID } else { nil }
        if request.off == false, let refused = CustomPacksFacade.refusal(for: request.tool, home: CLIProcess.home()),
           named == nil || named == refused.packID {
            try CommandContext.fail(CustomPackText.refusedChange(refused))
        }
        let target = try resolve(request.tool, tools: tools, off: request.off, screen: screen)
        if request.off {
            try await ProtectFlow.turnOff(target, propose: propose, screen: screen)
        } else if details {
            try await screen.details(target, home: ctx.requireHome(), limit: nil)
        } else {
            try await ProtectFlow.turnOn(target, screen: screen)
        }
    }

    /// A known name, or the nearest one when the person at a terminal
    /// confirms it. Never guesses for a script or an agent.
    private func resolve(_ tool: String, tools: ProtectTools, off: Bool, screen: ProtectScreen) throws -> ProtectTarget {
        switch tools.resolve(tool) {
        case .found(let target):
            return target
        case .nearest(let target):
            if off == false, CLIProcess.stdinIsTTY(), CLIProcess.stdoutIsTTY() {
                CommandContext.writeStdout(ProtectText.didYouMean(target, ink: screen.ink))
                guard let line = readAnswer() else {
                    // No answer at all (end of input): nothing echoed a
                    // newline, so end the prompt's line before saying so.
                    CommandContext.writeStdout("\n")
                    try CommandContext.fail("  Nothing changed.\n")
                }
                let answer = line.trimmingCharacters(in: .whitespaces).lowercased()
                if answer.isEmpty || answer == "y" || answer == "yes" { return target }
                try CommandContext.fail("  Nothing changed.\n")
            }
            try CommandContext.fail(ProtectText.nearest(typed: tool, target: target, off: off, ink: screen.ink))
        case .unknown:
            let near = tools.closest(tool).map { (command: $0.tool, name: ProtectView.name($0)) }
            try CommandContext.fail(ProtectRenderer.unknown(typed: DisplayedText.field(tool), closest: near, ink: screen.ink))
        }
    }
}

/// One line from the terminal (tests: the context's stdin text), or `nil`
/// at end of input, which reads as no.
private func readAnswer() -> String? {
    if let text = CLIProcess.context?.stdinText {
        guard text.isEmpty == false else { return nil }
        return text.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init)
    }
    return readLine()
}

/// `rv protect` arguments: one tool name (which may be several words, such
/// as `docker compose`), and `off` anywhere to remove.
struct ProtectRequest: Equatable {
    struct Refusal: Error {
        let message: String
    }

    static let offWord = "off"

    /// The words that are not `off`, in order.
    var names: [String]
    var off: Bool

    /// The names joined by a space: what `ProtectTools.resolve` looks up.
    var tool: String { names.joined(separator: " ") }

    /// The words as a rule sentence, or nil when they name a tool: one
    /// quoted word with a space, or three words or more, that is not a
    /// tool rv knows (`docker compose` stays a tool). With `off` it names
    /// the rule to take back, behind the owner check.
    func sentence(knownTool: (String) -> Bool) -> String? {
        guard knownTool(tool) == false else { return nil }
        let quoted = names.count == 1 && names[0].contains(" ")
        guard quoted || names.count >= Self.sentenceWords else { return nil }
        return tool
    }

    /// Unquoted words that read as a sentence, not one tool.
    static let sentenceWords = 3

    init(words: [String]) throws {
        off = words.contains(Self.offWord)
        names = words.filter { $0 != Self.offWord }
        guard names.isEmpty == false else {
            let program = CommandVocabulary.Command.protect.invocation
            throw Refusal(
                message: CLIErrorLine.text(
                    "Name a tool to protect, such as redis or terraform, or say a rule",
                    label: "For example:", commands: ["\(program) terraform"]))
        }
    }
}

/// The words `rv protect` prints outside its screens. One idea per line;
/// the next command last.
enum ProtectText {
    static func protect(_ target: ProtectTarget, off: Bool = false) -> String {
        "\(CommandVocabulary.Command.protect.invocation) \(target.tool)\(off ? " off" : "")"
    }

    /// `? Did you mean Terraform? (Y/n) `, the only question rv protect asks.
    static func didYouMean(_ target: ProtectTarget, ink: Ink) -> String {
        "\(ink.command("?")) Did you mean \(ink.name(ProtectView.name(target)))? \(ink.detail("(Y/n)")) "
    }

    static func oneAtATime(_ names: [String], off: Bool, ink: Ink) -> String {
        let program = CommandVocabulary.Command.protect.invocation
        return ink.error("Name one tool at a time", commands: names.map {
            "\(program) \(DisplayedText.field($0))\(off ? " off" : "")"
        })
    }

    static func required(_ target: ProtectTarget, ink: Ink) -> String {
        "\(ink.stopped) \(ProtectView.name(target)) stays protected: your team's policy requires it\n"
    }

    /// A script or agent typed a near miss: never a guess, the exact command.
    static func nearest(typed: String, target: ProtectTarget, off: Bool, ink: Ink) -> String {
        ink.error(
            "rv doesn't have a tool called \(DisplayedText.field(typed)). Did you mean \(ProtectView.name(target))?",
            commands: [protect(target, off: off)])
    }

    /// `rv protect redis off` from an agent or a script: a plain stop.
    static func onlyYou(_ command: String, ink: Ink) -> String {
        ink.error("Only you can turn protection off. Nothing changed.", label: ink.detail("Type it yourself:"), commands: [command])
    }
}

/// The two changes, after the name resolved. Both check `[packs]` first.
enum ProtectFlow {
    /// Tightening: no owner check. Only ever adds the pack, then proves
    /// rvd is using it with a test stop (fail closed: never ✓ unproven).
    static func turnOn(_ target: ProtectTarget, screen: ProtectScreen) async throws {
        let home = try CommandContext.requireHome(command: "protect")
        try preflightPackMutation(ids: [target.packID.rawValue])
        if try isOn(target, home: home) {
            try await screen.details(target, home: home, limit: 4)
            return
        }
        let ink = screen.ink
        let name = ProtectView.name(target)
        var steps = screen.steps()
        let undo = ProtectText.protect(target, off: true)
        let test = ProtectView.testCommand(home: home, packID: target.packID)
        steps.line(screen.header())
        steps.line()
        // Three steps fold into one line when they all pass (the bold look).
        steps.beginGroup(steps: test == nil ? 1 : 3, title: "\(CommandVocabulary.Command.protect.invocation) \(target.tool)")
        steps.begin("Turning on \(name)")
        do {
            try applyTightening(ids: [target.packID.rawValue], home: home)
        } catch {
            steps.abandon()
            steps.dropGroup()
            throw error
        }
        let checks = target.ruleCount == 1 ? "1 check" : "\(target.ruleCount) checks"
        steps.finish { .done("Turned on \(name)", detail: [checks, Ink.worthTiming($0)].compactMap { $0 }.joined(separator: " ")) }
        if let also = PackDisplay.alsoCovers[target.packID.rawValue] { steps.detail(also) }
        guard let test else {
            verdict(&steps, name: name, stops: stops(target, home: home, observing: ObservingState.current(home: home).isMachineWide), undo: undo)
            return
        }
        let observing = ObservingState.current(home: home)
        steps.begin("Waiting for rvd")
        let waited = ProtectProof.waitForRvd(test, pack: target.packID, home: home)
        switch waited {
        case .using:
            steps.finish { .done("rvd is using it", detail: Ink.worthTiming($0)) }
        case .noAnswer:
            steps.finish { _ in .watched("rvd isn't answering, so nothing is checked yet") }
            steps.dropGroup()
            steps.detail("\(name) is saved and starts the moment rvd is back.")
            steps.line()
            steps.line(ink.hint("Find out why:", command: "rv doctor"))
            return
        case .notUsing where observing.machine:
            // rvd's own answer while the machine observes is that it runs:
            // no proof either way.
            steps.finish { _ in .watched("rv is observing, so a test stop runs") }
            steps.dropGroup()
            steps.detail("\(name) is saved. \(CommandVocabulary.program) log lists what it would stop.")
            steps.line()
            steps.line(ink.hint("Undo it:", command: undo) + ink.detail(Screen.ownerTail))
            return
        case .notUsing:
            steps.finish { _ in .stopped("rvd let a test \(test) through") }
            steps.dropGroup()
            steps.detail("\(name) is saved, but rvd isn't using it.")
            steps.line()
            steps.line(ink.hint("Fix it:", command: "rv doctor"))
            throw ExitCode(1)
        }
        steps.begin("Testing a stop")
        let answer = ProtectProof.probe(test, home: home)
        switch answer {
        case .stopped(let rule) where rule.pack == target.packID:
            let words = observing.isMachineWide
                ? "rv would stop a test \(ink.name(test)) (observe mode logs it instead)"
                : "Stopped a test \(ink.name(test)) before it ran"
            steps.finish { .done(words, detail: Ink.worthTiming($0)) }
        case .stopped, .runs:
            steps.finish { _ in .stopped("rvd let a test \(test) through") }
            steps.dropGroup()
            steps.line()
            steps.line(ink.hint("Fix it:", command: "rv doctor"))
            throw ExitCode(1)
        case .noAnswer:
            // Not proven: the steps stay on screen, unfolded.
            steps.finish { _ in .watched("Couldn't run the test stop") }
            steps.dropGroup()
            steps.line()
            steps.line(ink.hint("Undo it:", command: undo) + ink.detail(Screen.ownerTail))
            return
        }
        verdict(&steps, name: name, stops: stops(target, home: home, observing: observing.isMachineWide), undo: undo)
    }

    /// `destroy, state rm and apply -auto-approve now stop`: the first few
    /// commands the tool's pack stops, from its own examples. While rv
    /// observes they still run, and it says so.
    static func stops(_ target: ProtectTarget, home: HomeDirectory, observing: Bool) -> String? {
        guard let checks = try? ProtectView.details(home: home, target: target).checks, checks.isEmpty == false else {
            return nil
        }
        let shown = checks.prefix(3).map(\.command)
        let list = shown.count == 1 ? shown[0] : shown.dropLast().joined(separator: ", ") + " and " + (shown.last ?? "")
        return observing ? "rv is observing: \(list) still run, and rv log lists them" : "\(list) now stop"
    }

    /// The steps fold into `✓ Terraform is protected  3 steps [0.9s]`, the
    /// grey detail under it, then the undo (the owner's to type).
    private static func verdict(_ steps: inout InkSteps, name: String, stops: String?, undo: String) {
        let ink = steps.ink
        steps.foldGroup("\(name) is protected", detail: stops, notify: "\(name) is protected")
        steps.line()
        steps.line(ink.hint("Undo it:", command: undo) + ink.detail(Screen.ownerTail))
    }

    /// Loosening: the owner check first, every time. Says what agents
    /// will be able to run before asking; never celebrates.
    static func turnOff(_ target: ProtectTarget, propose: Bool = false, screen: ProtectScreen) async throws {
        let home = try CommandContext.requireHome(command: "protect")
        let ink = screen.ink
        let name = ProtectView.name(target)
        try preflightPackMutation(ids: [target.packID.rawValue], enabling: false)
        if ManagedGate.requiredPacks(home: home).contains(target.packID) {
            try CommandContext.fail(ProtectText.required(target, ink: ink))
        }
        guard try isOn(target, home: home) else {
            CommandContext.writeStdout("\n\(ink.detail("○")) \(name) isn't protected. Nothing to do.\n")
            return
        }
        let summary = "turn off \(name) protection"
        let sheet = "turn off protection for \(name)"
        guard propose || LoosenRoute.isOwnerTerminal() else {
            try CommandContext.fail(ProtectText.onlyYou(ProtectText.protect(target, off: true), ink: ink),
                                    exitCode: OwnerConfirmation.refusalExitCode)
        }
        if propose {
            guard let authorization = try await packsOffAuthorization(
                summary, sheet: sheet, packs: [target.packID.rawValue], command: "protect", propose: true)
            else { return }
            try ConfigChangeAudit.$authorization.withValue(authorization) {
                try applyLoosening(ids: [target.packID.rawValue], home: home)
            }
            return
        }
        let began = Date()
        var steps = screen.steps()
        steps.line(screen.header())
        steps.line()
        if let loss = try? ProtectView.details(home: home, target: target), loss.checks.isEmpty == false {
            let first = loss.checks.prefix(2).map(\.command).joined(separator: ", ")
            let more = loss.checks.count - min(2, loss.checks.count)
            steps.detail("Agents will be able to run \(first)\(more > 0 ? " and \(more) more" : "").")
            steps.line()
        }
        let authorization: String
#if canImport(LocalAuthentication)
        steps.begin("Waiting for Touch ID")
        do {
            authorization = try await OwnerConfirmation.check(summary, sheet: sheet, announce: false)
        } catch let refused as OwnerConfirmation.Refused {
            steps.finish { _ in .stopped("Not approved. \(name) is still protected.") }
            CommandContext.writeStderr(refused.text)
            throw ExitCode(OwnerConfirmation.refusalExitCode)
        }
        steps.finish { .done("Approved with Touch ID", detail: Ink.worthTiming($0)) }
#else
        // The password is typed at this terminal: no spinner over it.
        authorization = try await OwnerConfirmation.require(summary, sheet: sheet)
#endif
        steps.begin("Turning off \(name)")
        try ConfigChangeAudit.$authorization.withValue(authorization) {
            try applyLoosening(ids: [target.packID.rawValue], home: home)
        }
        steps.finish { .done("rv stopped checking \(name)", detail: Ink.worthTiming($0)) }
        steps.line()
        steps.verdict("\(ink.name("◆ \(name) is not protected"))\(ink.timingIfWorthIt(Date().timeIntervalSince(began)).map { " " + $0 } ?? "")",
                      shimmer: false)
        steps.line()
        steps.line(ink.hint("Turn it back on:", command: ProtectText.protect(target)))
    }

    private static func isOn(_ target: ProtectTarget, home: HomeDirectory) throws -> Bool {
        do {
            return try PacksFacade.effectiveIDs(home: home).contains(target.packID)
        } catch let error as PacksCommandError {
            try failPackMutation(error, home: home)
        }
    }

    private static func applyLoosening(ids: [String], home: HomeDirectory) throws {
        do {
            _ = try PacksFacade.disable(home: home, ids: ids)
        } catch let error as PacksCommandError where error != .configUnwritable {
            try failPackMutation(error, home: home)
        } catch let unrecorded as ConfigChangeUnrecorded {
            try ConfigChangeRefusal.fail(command: "protect", unrecorded)
        } catch {
            try CommandContext.failError("\(PacksConfigStore.configURL(home: home).path) could not be written; nothing changed.")
        }
    }
}

/// Turns packs on with no owner check. `PacksFacade.enableTightening`
/// refuses any change that would leave a pack that was on off.
func applyTightening(ids: [String], home: HomeDirectory) throws {
    do {
        _ = try PacksFacade.enableTightening(home: home, ids: ids)
    } catch let error as PacksCommandError where error != .configUnwritable {
        try failPackMutation(error, home: home)
    } catch let unrecorded as ConfigChangeUnrecorded {
        try ConfigChangeRefusal.fail(command: "protect", unrecorded)
    } catch {
        try CommandContext.failError("\(PacksConfigStore.configURL(home: home).path) could not be written; nothing changed.")
    }
}

/// The command that turns a pack on, for explain and `rv packs test`:
/// `rv protect redis` when the pack has a tool name, else its id.
enum ProtectTurnOn {
    static func command(_ packID: PackID, home: HomeDirectory? = nil) -> String {
        let tools = home.map { try? ProtectTools.current(home: $0) } ?? (try? ProtectTools.bundled())
        let tool = tools?.target(packID)?.tool ?? packID.rawValue
        return "\(CommandVocabulary.Command.protect.invocation) \(tool)"
    }
}
