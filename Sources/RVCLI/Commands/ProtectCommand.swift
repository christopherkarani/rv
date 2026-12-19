import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVService

/// `rv protect <tool>` and `rv protect <tool> off` (G6, Packs v6b): the
/// everyday front door for packs, and since the second cut (Chris,
/// 2026-12-10) for rules too: `rv protect "never force push to main"` is
/// `rv rule "never force push to main"`, which only ever tightens. Plain tool names (`redis`, `terraform`),
/// typos get the nearest name. Adding protection asks nobody, so an agent
/// can add it before risky work; the output offers the undo. Turning it
/// off needs the owner check (Touch ID or the login password), like
/// `rv packs disable`, and the hook guard refuses it from an agent.
struct Protect: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: CommandVocabulary.Command.protect.rawValue,
        abstract: "Protect a tool (redis, terraform...) or say a rule in a sentence. Add off to remove a tool."
    )

    @Argument(help: "A tool name, such as redis or terraform, then off to remove protection; or a rule in a sentence.")
    var words: [String] = []

    @Flag(name: .customLong("propose"), help: "With off: send it to the owner as a proposal instead of asking now.")
    var propose = false

    func run() async throws {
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
            try CommandContext.fail("rv: the bundled packs cannot be read. Run rv doctor.\n")
        }
        // A sentence is a rule: `rv rule` compiles, tests and saves it, and
        // refuses anything looser. A known tool name always wins.
        if let sentence = request.sentence(knownTool: { if case .found = tools.resolve($0) { true } else { false } }) {
            var rule = try RuleAdd.parse([sentence])
            try await rule.run()
            return
        }
        // A multi-word name (`docker compose`, `github actions`) must be a
        // name rv knows as written; anything else is two tools.
        if request.names.count > 1 {
            guard case .found = tools.resolve(request.tool) else {
                try CommandContext.fail(ProtectText.oneAtATime(request.names[0], off: request.off))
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
        let target = try resolve(request.tool, tools: tools, off: request.off)
        if request.off {
            try await ProtectFlow.turnOff(target, propose: propose)
        } else {
            try ProtectFlow.turnOn(target)
        }
    }

    /// A known name, or the nearest one when the person at a terminal
    /// confirms it. Never guesses for a script or an agent.
    private func resolve(_ tool: String, tools: ProtectTools, off: Bool) throws -> ProtectTarget {
        switch tools.resolve(tool) {
        case .found(let target):
            return target
        case .nearest(let target):
            if off == false, CLIProcess.stdinIsTTY(), CLIProcess.stdoutIsTTY() {
                CommandContext.writeStdout("  \(target.name)? ⏎ ")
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
            try CommandContext.fail(ProtectText.nearest(typed: tool, target: target, off: off))
        case .unknown:
            try CommandContext.fail(ProtectText.unknown(typed: tool))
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
    /// tool rv knows (`docker compose` stays a tool). Never with `off`:
    /// removing goes through the tool path and its owner check.
    func sentence(knownTool: (String) -> Bool) -> String? {
        guard off == false, knownTool(tool) == false else { return nil }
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
                message: "rv: name a tool to protect, such as redis or terraform, or say a rule.\n→ \(program) TOOL\n")
        }
    }
}

/// The words `rv protect` prints. One idea per line; the next command last.
enum ProtectText {
    static func protect(_ target: ProtectTarget, off: Bool = false) -> String {
        "\(CommandVocabulary.Command.protect.invocation) \(target.tool)\(off ? " off" : "")"
    }

    static func turnedOn(_ target: ProtectTarget) -> String {
        let rules = target.ruleCount == 1 ? "1 rule checks" : "\(target.ruleCount) rules check"
        return "  ✓ \(target.name) is protected. \(rules) its commands.\n"
            + "  → Undo: \(protect(target, off: true))\n"
    }

    static func alreadyOn(_ target: ProtectTarget) -> String {
        "  ✓ \(target.name) is already protected.\n"
    }

    static func turnedOff(_ target: ProtectTarget) -> String {
        "  ✓ \(target.name) is no longer protected.\n"
            + "  → Turn it back on: \(protect(target))\n"
    }

    static func alreadyOff(_ target: ProtectTarget) -> String {
        "  \(target.name) is not protected.\n"
    }

    static func oneAtATime(_ first: String, off: Bool) -> String {
        "rv: name one tool at a time.\n→ \(CommandVocabulary.Command.protect.invocation) \(DisplayedText.field(first))\(off ? " off" : "")\n"
    }

    static func required(_ target: ProtectTarget) -> String {
        "rv: \(target.name) stays protected: your organization's policy requires it.\n"
    }

    static func nearest(typed: String, target: ProtectTarget, off: Bool) -> String {
        "rv: no tool is named \(DisplayedText.field(typed)). Did you mean \(target.name)?\n"
            + "→ \(protect(target, off: off))\n"
    }

    static func unknown(typed: String) -> String {
        "rv: no tool is named \(DisplayedText.field(typed)).\n→ \(CommandVocabulary.Command.packs.invocation) --all\n"
    }
}

/// The two changes, after the name resolved. Both check `[packs]` first.
enum ProtectFlow {
    /// Tightening: no owner check. Only ever adds the pack.
    static func turnOn(_ target: ProtectTarget) throws {
        let home = try CommandContext.requireHome(command: "protect")
        try preflightPackMutation(ids: [target.packID.rawValue])
        if try isOn(target, home: home) {
            CommandContext.writeStdout(ProtectText.alreadyOn(target))
            return
        }
        try applyTightening(ids: [target.packID.rawValue], home: home)
        CommandContext.writeStdout(ProtectText.turnedOn(target))
    }

    /// Loosening: the owner check first, every time.
    static func turnOff(_ target: ProtectTarget, propose: Bool = false) async throws {
        let home = try CommandContext.requireHome(command: "protect")
        try preflightPackMutation(ids: [target.packID.rawValue], enabling: false)
        if ManagedGate.requiredPacks(home: home).contains(target.packID) {
            try CommandContext.fail(ProtectText.required(target))
        }
        guard try isOn(target, home: home) else {
            CommandContext.writeStdout(ProtectText.alreadyOff(target))
            return
        }
        guard let authorization = try await packsOffAuthorization(
            "turn off \(target.name) protection (\(target.packID.rawValue))",
            sheet: "turn off protection for \(target.name)",
            packs: [target.packID.rawValue], command: "protect", propose: propose)
        else {
            return
        }
        try ConfigChangeAudit.$authorization.withValue(authorization) {
            try applyLoosening(ids: [target.packID.rawValue], home: home)
        }
        CommandContext.writeStdout(ProtectText.turnedOff(target))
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
            try CommandContext.fail("rv: \(PacksConfigStore.configURL(home: home).path) could not be written; nothing changed.\n")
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
        try CommandContext.fail("rv: \(PacksConfigStore.configURL(home: home).path) could not be written; nothing changed.\n")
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
