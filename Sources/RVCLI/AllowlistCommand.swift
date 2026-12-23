import ArgumentParser
import Foundation
import RVDomain
import RVEngine
import RVPolicy
import RVService

enum AllowlistCLI {
    static func home(
        from environment: [String: String] = CLIProcess.environment()
    ) -> HomeDirectory? {
        HomeDirectory(validating: environment["HOME"] ?? "")
    }

    static func requireHome(
        from environment: [String: String] = CLIProcess.environment()
    ) throws -> HomeDirectory {
        guard let home = home(from: environment) else {
            try CommandContext.failHomeMissing(command: "allowlist")
        }
        return home
    }

    static func store(home: HomeDirectory) -> AllowlistStore {
        AllowlistStore(baseDirectory: RVPolicyPaths.configDirectory(home: home))
    }

    /// The stored file is not one rv can read.
    static let invalid = Stop("invalid allowlist.toml", exit: ExitStatus.notFound.rawValue)
}

struct AllowlistCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "allowlist",
        abstract: "Manage permanent user-layer allowlist exceptions.",
        subcommands: [
            AllowlistAdd.self,
            AllowlistAddCommand.self,
            AllowlistRemove.self,
            AllowlistList.self,
            AllowlistValidate.self,
        ]
    )
}

struct AllowlistLayerFlags: ParsableArguments {
    @Flag(name: .customLong("user"), help: "User layer (default; only writable layer).")
    var user = false

    @Flag(name: .customLong("project"), help: "Project layer (not in v1).")
    var project = false

    @Flag(name: .customLong("system"), help: "System layer (not in v1).")
    var system = false
}

/// What every allowlist change shares: where it writes and how its errors read.
protocol AllowlistChange: GateCommand {
    var layer: AllowlistLayerFlags { get }
    var format: FormatFlags { get }
    func change(home: HomeDirectory, world: World) throws(Stop) -> GateChange
}

extension AllowlistChange {
    func step(in world: World) throws(Stop) -> GateStep {
        guard layer.project == false, layer.system == false else {
            throw .usage("--project/--system not in v1")
        }
        return .make(try change(home: try world.requireHome(), world: world))
    }

    static func stop(for error: any Error) -> Stop {
        if case OwnerConfigWriteError.unreadable = error { return AllowlistCLI.invalid }
        guard let refusal = OwnerGateRefusal(error) else { return Stop("could not write allowlist.toml") }
        return Stop(
            refusal.headline(subject: .allowlistEntry), needsOwner: refusal.exitCode == OwnerConfirmation.refusalExitCode,
            exit: refusal.exitCode)
    }

    /// `--reason`, without which no exception is stored.
    func required(_ reason: String) throws(Stop) -> String {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { throw .usage("reason required") }
        return trimmed
    }
}

struct AllowlistAdd: AllowlistChange {
    static let configuration = CommandConfiguration(
        commandName: "add",
        abstract: "Add a rule-id exception."
    )

    @Argument(help: "Rule id (colon or slash form).")
    var rule: String

    @Option(name: [.customShort("r"), .customLong("reason")], help: "Required reason.")
    var reason: String

    @Flag(name: .customLong("propose"), help: "Send it to the owner as a proposal; change nothing now.")
    var propose = false

    @OptionGroup
    var layer: AllowlistLayerFlags

    @OptionGroup
    var format: FormatFlags

    func change(home: HomeDirectory, world: World) throws(Stop) -> GateChange {
        let reason = try required(reason)
        guard let ruleID = parseAllowlistRuleID(rule) else { throw .usage("invalid rule id") }
        // An exception is looser: from an agent or a script it becomes a
        // proposal the owner approves later; nothing changes here.
        return GateChange(
            summary: "add allowlist exception for rule \(rule)", sheet: "let \(rule) run (allowlist)",
            asks: .ownerOrProposal(.allowRule(rule: ruleID.rawValue, reason: reason), proposeOnly: propose),
            write: { authority in
                try AllowlistCLI.store(home: home).add(
                    AllowlistEntry(selector: .rule(ruleID), reason: reason, addedAt: world.now),
                    tty: world.terminal, by: authority)
                return Reply("added \(DisplayedText.field(ruleID.rawValue))\n")
            })
    }
}

struct AllowlistAddCommand: AllowlistChange {
    static let configuration = CommandConfiguration(
        commandName: "add-command",
        abstract: "Add an exact-command exception."
    )

    @Argument(help: "Exact command text.")
    var command: String

    @Option(name: [.customShort("r"), .customLong("reason")], help: "Required reason.")
    var reason: String

    @Flag(name: .customLong("propose"), help: "Send it to the owner as a proposal; change nothing now.")
    var propose = false

    @OptionGroup
    var layer: AllowlistLayerFlags

    @OptionGroup
    var format: FormatFlags

    func change(home: HomeDirectory, world: World) throws(Stop) -> GateChange {
        let reason = try required(reason)
        let shell = ShellCommand(rawValue: command)
        return GateChange(
            summary: "add allowlist exception for an exact command", sheet: "let one exact command run (allowlist)",
            asks: .ownerOrProposal(.allowCommand(command: command, reason: reason), proposeOnly: propose),
            write: { authority in
                let entry = AllowlistEntry(
                    selector: .exactCommand(EvaluationWorld.matchingView(of: shell)),
                    reason: reason,
                    addedAt: world.now,
                    maskedPayloadDigest: maskedPayloadContentDigest(Normalize.maskedSegments(of: shell)),
                    invocationDigest: maskedPayloadContentDigest(Normalize.invocationPrefix(of: shell)))
                try AllowlistCLI.store(home: home).add(entry, tty: world.terminal, by: authority)
                return Reply("added exact command\n")
            })
    }
}

struct AllowlistRemove: AllowlistChange {
    static let configuration = CommandConfiguration(
        commandName: "remove",
        abstract: "Remove a user-layer exception."
    )

    @Argument(help: "Rule id or exact command.")
    var target: String

    @OptionGroup
    var layer: AllowlistLayerFlags

    @OptionGroup
    var format: FormatFlags

    /// Removing an exception only makes rv stricter: no owner check
    /// (Chris, 19 Dec: no Touch ID unless it protects something).
    func change(home: HomeDirectory, world: World) throws(Stop) -> GateChange {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = EvaluationWorld.matchingView(of: ShellCommand(rawValue: trimmed)).rawValue
        return GateChange(
            summary: "remove an allowlist exception", asks: .nobody(tightening: "allowlist exception removed"),
            write: { authority in
                let removed = try AllowlistCLI.store(home: home).remove(
                    matching: trimmed, tty: world.terminal,
                    exactCommandAliases: normalized == trimmed ? [] : [normalized], by: authority)
                return Reply("removed \(removed)\n")
            })
    }
}

struct AllowlistList: ReadCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List user-layer allowlist rows."
    )

    @OptionGroup
    var format: FormatFlags

    func answer(in world: World) throws(Stop) -> Reply {
        let entries: [AllowlistEntry]
        switch AllowlistCLI.store(home: try world.requireHome()).loadForValidate(workspacePath: world.workspace) {
        case .missing, .symlinkIntoWorkspace: entries = []
        case .invalid: throw AllowlistCLI.invalid
        case .ok(let stored): entries = stored
        }
        let now = world.now
        if format.json || format.robot {
            return try Reply(.allowlistList(allowlistRobotRows(from: entries, now: now)))
        }
        guard entries.isEmpty == false else { return Reply("no allowlist rows\n") }
        return Reply(entries.map { Self.row($0, now: now) }.joined())
    }

    static func row(_ entry: AllowlistEntry, now: Date) -> String {
        let end = "\(DisplayedText.field(entry.reason))\(entry.isActive(at: now) ? "" : " (expired)")\n"
        switch entry.selector {
        case .rule(let ruleID):
            return "rule \(DisplayedText.field(ruleID.rawValue)) — \(end)"
        case .exactCommand(let command):
            let scope = entry.repo.map { " in \(DisplayedText.field($0))" } ?? ""
            return "exact \(DisplayedText.field(command.rawValue))\(scope) — \(end)"
        }
    }
}

struct AllowlistValidate: ReadCommand {
    static let configuration = CommandConfiguration(
        commandName: "validate",
        abstract: "Validate user allowlist.toml."
    )

    func answer(in world: World) throws(Stop) -> Reply {
        switch AllowlistCLI.store(home: try world.requireHome()).loadForValidate(workspacePath: world.workspace) {
        case .missing: return Reply("allowlist: missing (ok)\n")
        case .symlinkIntoWorkspace:
            throw Stop("allowlist.toml resolves into the workspace", exit: ExitStatus.notFound.rawValue)
        case .invalid(let error): throw Stop(String(describing: error), exit: ExitStatus.notFound.rawValue)
        case .ok: return Reply("allowlist: ok\n")
        }
    }
}
