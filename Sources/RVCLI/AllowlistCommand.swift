import ArgumentParser
import Foundation
import RVDomain
import RVEngine
import RVHistory
import RVIPC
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

    func refuseUnsupported() throws {
        if project || system {
            try CommandContext.fail("rv allowlist: --project/--system not in v1\n", exitCode: ExitStatus.usage.rawValue)
        }
    }
}

struct AllowlistAdd: AsyncParsableCommand {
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

    func run() async throws {
        try layer.refuseUnsupported()
        let ctx = CommandContext.current(command: "allowlist", format: format)
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else {
            try ctx.fail("rv allowlist add: reason required\n", exitCode: ExitStatus.usage.rawValue)
        }
        guard let ruleID = parseAllowlistRuleID(rule) else {
            try ctx.fail("rv allowlist add: invalid rule id\n", exitCode: ExitStatus.usage.rawValue)
        }
        // An exception is looser: from an agent or a script it becomes a
        // proposal the owner approves later; nothing changes here.
        let route = try await LoosenRoute.ownerOrProposal(
            .allowRule(rule: ruleID.rawValue, reason: trimmed),
            summary: "add allowlist exception for rule \(rule)", command: "allowlist add", propose: propose)
        guard case .owner(let authorization) = route else { return }
        let entry = AllowlistEntry(
            selector: .rule(ruleID),
            reason: trimmed,
            addedAt: Date()
        )
        do {
            try await ConfigChangeAudit.$authorization.withValue(authorization) {
                try AllowlistCLI.store(home: try ctx.requireHome()).add(entry, tty: ctx.tty)
            }
            ctx.writeStdout("added \(DisplayedText.field(ruleID.rawValue))\n")
        } catch OwnerConfigWriteError.unreadable {
            try ctx.fail("rv allowlist add: invalid allowlist.toml\n", exitCode: 2)
        } catch OwnerConfigWriteError.unwritable {
            try ctx.fail("rv allowlist add: could not write allowlist.toml\n")
        } catch {
            try ctx.failOwnerGate(error, command: "allowlist add", subject: .allowlistEntry)
        }
    }
}

struct AllowlistAddCommand: AsyncParsableCommand {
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

    @Flag(name: .customLong("here"), help: "Only in this repo (the git root above the current folder).")
    var here = false

    @Option(name: .customLong("workspace"), help: "Only in this repo folder (resolved, symlinks followed).")
    var workspacePath: String?

    @OptionGroup
    var layer: AllowlistLayerFlags

    @OptionGroup
    var format: FormatFlags

    func validate() throws {
        if here, workspacePath != nil { throw ValidationError("give --here or --workspace, not both") }
    }

    func run() async throws {
        try layer.refuseUnsupported()
        let ctx = CommandContext.current(command: "allowlist", format: format)
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else {
            try ctx.fail("rv allowlist add-command: reason required\n", exitCode: ExitStatus.usage.rawValue)
        }
        var workspace: String?
        if here || workspacePath != nil {
            let asked = workspacePath.map { AllowlistScope.expandingHome($0) } ?? CLIProcess.workspacePath()
            guard let resolved = AllowlistScope.repo(for: asked, gitRoot: here) else {
                try ctx.fail(
                    "rv allowlist add-command: \(DisplayedText.field(asked)) is not a folder rv can resolve, "
                        + "or it is a system folder or holds your home folder. Nothing changed.\n", exitCode: ExitStatus.usage.rawValue)
            }
            workspace = resolved
        }
        // The owner approves the command they can read: the whole of it,
        // escaped as allow-once's prompt escapes it, and never cut.
        guard let summary = AllowlistCommandPromptText.summary(command: command, workspace: workspace) else {
            try ctx.fail(
                "rv allowlist add-command: the command is too long to show in full in the owner's prompt. "
                    + "Nothing changed.\n", exitCode: ExitStatus.usage.rawValue)
        }
        let route = try await LoosenRoute.ownerOrProposal(
            .allowCommand(command: command, reason: trimmed, workspace: workspace),
            summary: summary, command: "allowlist add-command",
            propose: propose)
        guard case .owner(let authorization) = route else { return }
        let shell = ShellCommand(rawValue: command)
        let matchingView = EvaluationWorld.matchingView(of: shell)
        let entry = AllowlistEntry(
            selector: .exactCommand(matchingView),
            reason: trimmed,
            addedAt: Date(),
            maskedPayloadDigest: maskedPayloadContentDigest(Normalize.maskedSegments(of: shell)),
            invocationDigest: maskedPayloadContentDigest(Normalize.invocationPrefix(of: shell)),
            workspace: workspace
        )
        do {
            try await ConfigChangeAudit.$authorization.withValue(authorization) {
                try AllowlistCLI.store(home: try ctx.requireHome()).add(entry, tty: ctx.tty)
            }
            ctx.writeStdout(workspace.map { "added exact command in \(DisplayedText.field($0))\n" } ?? "added exact command\n")
        } catch OwnerConfigWriteError.unreadable {
            try ctx.fail("rv allowlist add-command: invalid allowlist.toml\n", exitCode: 2)
        } catch OwnerConfigWriteError.unwritable {
            try ctx.fail("rv allowlist add-command: could not write allowlist.toml\n")
        } catch {
            try ctx.failOwnerGate(error, command: "allowlist add-command", subject: .allowlistEntry)
        }
    }
}

struct AllowlistRemove: AsyncParsableCommand {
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

    func run() async throws {
        try layer.refuseUnsupported()
        let authorization = try await OwnerConfirmation.require("remove allowlist exception \(target)")
        let ctx = CommandContext.current(command: "allowlist", format: format)
        do {
            let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = EvaluationWorld.matchingView(of: ShellCommand(rawValue: trimmed)).rawValue
            let removed = try await ConfigChangeAudit.$authorization.withValue(authorization) {
                try AllowlistCLI.store(home: try ctx.requireHome()).remove(
                    matching: trimmed,
                    tty: ctx.tty,
                    exactCommandAliases: normalized == trimmed ? [] : [normalized]
                )
            }
            ctx.writeStdout("removed \(removed)\n")
        } catch OwnerConfigWriteError.unreadable {
            try ctx.fail("rv allowlist remove: invalid allowlist.toml\n", exitCode: 2)
        } catch OwnerConfigWriteError.unwritable {
            try ctx.fail("rv allowlist remove: could not write allowlist.toml\n")
        } catch {
            try ctx.failOwnerGate(error, command: "allowlist remove", subject: .allowlistEntry)
        }
    }
}

struct AllowlistList: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List user-layer allowlist rows."
    )

    @OptionGroup
    var format: FormatFlags

    func run() async throws {
        let ctx = CommandContext.current(command: "allowlist", format: format)
        let now = Date()
        switch AllowlistCLI.store(home: try ctx.requireHome()).loadForValidate(
            workspacePath: CLIProcess.workspacePath()
        ) {
        case .missing, .symlinkIntoWorkspace:
            if ctx.explicitRobot {
                let document = RobotDocument.allowlistList([])
                ctx.writeStdout(try document.render() + "\n")
            } else {
                ctx.writeStdout("no allowlist rows\n")
            }
        case .invalid:
            try ctx.fail("rv allowlist list: invalid allowlist.toml\n", exitCode: 2)
        case .ok(let entries):
            if ctx.explicitRobot {
                let document = RobotDocument.allowlistList(allowlistRobotRows(from: entries, now: now))
                ctx.writeStdout(try document.render() + "\n")
            } else {
                if entries.isEmpty {
                    ctx.writeStdout("no allowlist rows\n")
                    return
                }
                for entry in entries {
                    let mark = entry.isActive(at: now) ? "" : " (expired)"
                    switch entry.selector {
                    case .rule(let ruleID):
                        ctx.writeStdout("rule \(DisplayedText.field(ruleID.rawValue)) — \(DisplayedText.field(entry.reason))\(mark)\n")
                    case .exactCommand(let command):
                        let scope = entry.workspace.map { " in \(DisplayedText.field($0))" } ?? ""
                        ctx.writeStdout("exact \(DisplayedText.field(command.rawValue))\(scope) — \(DisplayedText.field(entry.reason))\(mark)\n")
                    }
                }
            }
        }
    }
}

struct AllowlistValidate: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "validate",
        abstract: "Validate user allowlist.toml."
    )

    func run() async throws {
        switch AllowlistCLI.store(home: try CommandContext.requireHome(command: "allowlist")).loadForValidate(
            workspacePath: CLIProcess.workspacePath()
        ) {
        case .missing:
            CommandContext.writeStdout("allowlist: missing (ok)\n")
        case .symlinkIntoWorkspace:
            try CommandContext.fail(
                "rv allowlist validate: allowlist.toml resolves into workspace\n",
                exitCode: 2
            )
        case .invalid(let error):
            try CommandContext.fail(
                "rv allowlist validate: \(String(describing: error))\n",
                exitCode: 2
            )
        case .ok:
            CommandContext.writeStdout("allowlist: ok\n")
        }
    }
}

/// What the owner's prompt names for `rv allowlist add-command`: the exact
/// command, through `DisplayedText.approvalField` as
/// `AllowOncePromptText` shows one, so the sheet shows what is allowed.
/// Nil when it does not fit in full; the caller refuses then.
/// The prompt is also the `owner.action` audit subject, so a credential
/// on the line is redacted first (`CommandLineRedaction`); the entry
/// itself is still bound to the exact command.
enum AllowlistCommandPromptText {
    static func summary(command: String, workspace: String? = nil) -> String? {
        let shown = DisplayedText.approvalField(CommandLineRedaction.redact(command))
        guard shown.unicodeScalars.count <= AllowOncePromptText.maxCommandScalars else { return nil }
        let scope: String
        if let workspace {
            let folder = DisplayedText.approvalField(workspace)
            guard folder.unicodeScalars.count <= AllowOncePromptText.maxCwdScalars else { return nil }
            scope = "only in \(folder)"
        } else {
            scope = "in every folder"
        }
        let summary = "add an allowlist exception for exactly \"\(shown)\" \(scope)"
        guard summary.utf8.count <= ConfirmOwnerActionParams.maxSummaryBytes else { return nil }
        return summary
    }
}

/// Where `--here` and `--workspace` limit an exact-command exception: the
/// path resolved by `realpath` (symlinks followed, so a link cannot widen
/// it), then, for `--here`, the nearest folder above it holding `.git`.
enum AllowlistScope {
    static func repo(for path: String, gitRoot: Bool) -> String? {
        guard let resolved = AllowlistWorkspace.canonical(path) else { return nil }
        var root = resolved
        if gitRoot {
            var candidate = resolved
            while candidate != "/" {
                if FileManager.default.fileExists(atPath: candidate + "/.git") { root = candidate; break }
                candidate = (candidate as NSString).deletingLastPathComponent
            }
        }
        guard AllowlistWorkspace.isCanonicalForm(root), containsHome(root) == false else { return nil }
        return root
    }

    /// `~` and `~/…` against `HOME`, as a shell would before rv sees it.
    static func expandingHome(_ path: String, home: String? = CLIProcess.environment()["HOME"]) -> String {
        guard path == "~" || path.hasPrefix("~/"), let home, home.hasPrefix("/") else {
            return path
        }
        return home + path.dropFirst()
    }

    /// A scope may not hold the home directory: home itself or a folder
    /// above it would let the command through across every repo.
    static func containsHome(_ root: String, home: String? = CLIProcess.environment()["HOME"]) -> Bool {
        guard let home else { return false }
        let resolvedHome = AllowlistWorkspace.canonical(home) ?? home
        return resolvedHome == root || resolvedHome.hasPrefix(root + "/")
    }
}
