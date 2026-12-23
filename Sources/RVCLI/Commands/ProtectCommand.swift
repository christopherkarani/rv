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

/// `rv protect`, the everyday door for packs and rules (mockup
/// https://claude.ai/artifact/N6jDhJVBEWzJvKYcPjGEQx, approved 22 Dec
/// 2026). Bare, it shows what each tool stopped this week; `--all` lists
/// every tool; a tool name (`on`) turns its packs on, says what they would
/// have stopped in the last seven days and proves them with a test stop
/// through rvd; `found` does that for every tool on this Mac; `off` turns
/// one off for an hour, for today or until the owner turns it on; `allow
/// "<command>"` lets one command run in one project and `stop` takes that
/// back; a sentence is a rule (`rv rule`), and the sentence with `off`
/// takes the rule back. Adding asks nobody, so an agent can add protection
/// before risky work; anything looser needs the owner at a terminal, and
/// the hook guard refuses it from an agent.
struct Protect: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: CommandVocabulary.Command.protect.rawValue,
        abstract: "See what rv stops, protect a tool (redis, terraform...), or say a rule. Add off to remove."
    )

    @Argument(help: ArgumentHelp(
        "A tool name, such as redis or terraform, then off (1h, today or forever) to remove protection, or allow and a command in quotes; found, for every tool on this Mac; or a rule in a sentence."))
    var words: [String] = []

    @Flag(name: .customLong("all"), help: "Every tool rv can protect, grouped by kind.")
    var all = false

    @Flag(name: .customLong("details"), help: "With a tool: every command it stops.")
    var details = false

    @Flag(name: .customLong("everywhere"), help: "With allow or stop: in every project, not only this one.")
    var everywhere = false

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
        if words == [ProtectRequest.foundWord] {
            try await ProtectFound.run(screen: screen, home: ctx.requireHome())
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
        if ProtectUnknown.keyWords.contains(request.tool.lowercased()), request.off == false {
            try ProtectUnknown.keys(home: ctx.requireHome(), screen: screen)
            return
        }
        // A sentence is a rule: read, tested and saved, only ever stricter;
        // with off, the owner takes it back. A known tool name always wins.
        let known: (String) -> Bool = { if case .found = tools.resolve($0) { true } else { false } }
        // `git allow "git push --force"`: one command, in one project.
        if let one = ProtectRequest.OneCommand(words: words, knownTool: known), case .found(let target) = tools.resolve(one.tool) {
            try await ProtectAllow.run(one, target: target, everywhere: everywhere, screen: screen)
            return
        }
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
                let targets = request.names.compactMap { name -> ProtectTarget? in
                    if case .found(let target) = tools.resolve(name) { target } else { nil }
                }
                if request.off == false, details == false, targets.count == request.names.count {
                    try ProtectFlow.turnOn(targets, screen: screen, command: CommandVocabulary.Command.protect.rawValue)
                    return
                }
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
            try await ProtectFlow.turnOff(target, lasting: request.lasting, propose: propose, screen: screen)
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
            if off == false, let home = try? CommandContext.requireHome(command: "protect"),
               let page = ProtectUnknown.seen(tool, home: home, screen: screen) {
                try CommandContext.fail(page)
            }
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
/// as `docker compose`), `off` anywhere to remove, with how long after it,
/// and `on` last, which is what a bare name means.
struct ProtectRequest: Equatable {
    struct Refusal: Error {
        let message: String
    }

    static let offWord = "off", onWord = "on", foundWord = "found"

    /// How long off lasts.
    enum Lasting: Equatable {
        case seconds(TimeInterval)
        case today
        case untilTurnedOn

        /// `1h`, `90m`, `today`, `forever`; nil for any other word.
        init?(_ word: String) {
            switch word.lowercased() {
            case "today": self = .today
            case "forever": self = .untilTurnedOn
            case let word:
                guard let unit = word.last, let count = Int(word.dropLast()), count > 0, count <= 100_000 else { return nil }
                switch unit {
                case "m": self = .seconds(TimeInterval(count) * 60)
                case "h": self = .seconds(TimeInterval(count) * 60 * 60)
                default: return nil
                }
            }
        }
    }

    /// `git allow "git push --force"`, `git stop "git push --force"`.
    struct OneCommand: Equatable {
        var tool: String
        var allow: Bool
        var command: String

        /// Only when the words before `allow` or `stop` name a tool rv
        /// knows; "never allow …" stays a sentence.
        init?(words: [String], knownTool: (String) -> Bool) {
            guard let verb = words.firstIndex(where: { $0 == "allow" || $0 == "stop" }), verb > 0, verb + 1 < words.count
            else { return nil }
            let tool = words[..<verb].joined(separator: " ")
            guard knownTool(tool) else { return nil }
            self.tool = tool
            allow = words[verb] == "allow"
            command = words[(verb + 1)...].joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// The words that are neither `off` nor how long, in order.
    var names: [String]
    var off: Bool
    /// Nil when it wasn't said.
    var lasting: Lasting?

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
        var names = words.filter { $0 != Self.offWord }
        if let at = words.firstIndex(of: Self.offWord), at > 0, at + 1 < words.count, let lasting = Lasting(words[at + 1]) {
            self.lasting = lasting
            names.remove(at: at)
        }
        if off == false, names.count > 1, names.last == Self.onWord { names.removeLast() }
        self.names = names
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
