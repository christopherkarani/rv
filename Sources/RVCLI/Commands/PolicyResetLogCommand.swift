import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVPresentation

/// `rv policy reset-log [--save]`: the way out of a lost or damaged machine
/// revision log, which every policy save refuses to write past. Without
/// `--save` it only says what the log's state is and which rules the new
/// history would start from. `--save` takes the same owner check as
/// `rv policy rollback --save`. The rules in force do not change; the
/// earlier revisions are gone, so `rv policy rollback` cannot reach them.
struct PolicyResetLogCommand: AsyncParsableCommand, CommandUsage {
    static let configuration = CommandConfiguration(
        commandName: "reset-log",
        abstract: "Start a lost or damaged policy history over from the rules in use now."
    )

    static let usage = [HelpRow(name: "rv policy reset-log [--save] [--json]")]

    @Flag(name: .customLong("save"), help: "Start the history over (asks for owner approval).")
    var save = false

    @OptionGroup
    var format: FormatFlags

    func run() async throws {
        let ctx = CommandContext.current(command: "policy reset-log", format: format)
        let home = try ctx.requireHome()
        let workspace = URL(fileURLWithPath: CLIProcess.workspacePath(), isDirectory: true)
        try await PolicyResetLogRun.execute(
            session: PolicyWorkspace(home: home, workspace: workspace),
            save: save,
            robot: ctx.explicitRobot,
            confirm: { try await OwnerConfirmation.require($0) }
        )
    }
}

enum PolicyResetLogRun {
    enum Outcome: String, Sendable, Codable {
        /// The history is whole, or the next save completes it.
        case notNeeded = "not_needed"
        case preview
        case reset
    }

    /// The whole command after argument parsing. The write is bound to the
    /// rules the preview showed: a `policy.toml` or a log that moved while
    /// the owner was asked refuses with nothing written.
    static func execute(
        session: PolicyWorkspace,
        save: Bool,
        robot: Bool,
        confirm: (String) async throws -> OwnerApproval
    ) async throws {
        let preview: PolicyWorkspace.MachineLogReset
        do {
            preview = try session.previewMachineLogReset()
        } catch TypedRuleStoreError.invalidFile {
            // A file that does not load is not sealed as history.
            try CommandContext.fail(PolicyFileErrorText.layers(session.documentFailures()))
        } catch {
            try CommandContext.fail(failure(error))
        }
        guard preview.condition.needsReset else {
            CommandContext.writeStdout(try render(preview, outcome: .notNeeded, robot: robot))
            return
        }
        guard save else {
            CommandContext.writeStdout(try render(preview, outcome: .preview, robot: robot))
            return
        }
        if robot == false {
            // The owner sees what they approve before the prompt.
            CommandContext.writeStdout(summary(preview))
        }
        let approval = try await confirm("start the policy history over from the rules in use now")
        do {
            try session.resetMachineLog(preview, by: .owner(approval))
        } catch let unrecorded as ConfigChangeUnrecorded {
            try ConfigChangeRefusal.fail(command: "policy reset-log", unrecorded)
        } catch {
            try CommandContext.fail(failure(error))
        }
        CommandContext.writeStdout(
            robot ? try render(preview, outcome: .reset, robot: true) : "started over: these rules are r1\n")
    }

    static func render(
        _ preview: PolicyWorkspace.MachineLogReset, outcome: Outcome, robot: Bool
    ) throws -> String {
        guard robot else {
            switch preview.condition {
            case .intact:
                return "the policy history is intact; nothing to start over\n"
            case .interruptedSave:
                return "a policy save was cut short; the next policy save completes it, history kept\n"
            case .missing, .damaged:
                return summary(preview) + "preview only: nothing was written; add --save to start over\n"
            }
        }
        do {
            return try RobotJSON.encode(
                PolicyResetLogRobotDocument(preview, outcome: outcome), options: .compactISO8601) + "\n"
        } catch {
            try CommandContext.failError("encode failed")
        }
    }

    private static func summary(_ preview: PolicyWorkspace.MachineLogReset) -> String {
        let rules = preview.document.rules
        var lines = [
            "policy history: \(word(preview.condition))",
            "  start over at r1 from the machine rules in use now (\(rules.count)):",
        ]
        lines += rules.isEmpty ? ["    (none)"] : rules.map { "    \(formatDocumentRule($0))" }
        lines.append("  the rules stay as they are; earlier revisions can't be restored after this")
        return lines.joined(separator: "\n") + "\n"
    }

    static func word(_ condition: MachineLogCondition) -> String {
        switch condition {
        case .intact: "intact"
        case .interruptedSave: "interrupted save"
        case .missing: "missing"
        case .damaged: "failed verification"
        }
    }

    private static func failure(_ error: any Error) -> String {
        switch error {
        case TypedRuleStoreError.headChanged:
            CLIErrorLine.text(
                "the policy changed while you were asked; nothing was changed", detail: ["re-run to review it"])
        case TypedRuleStoreError.lockFailed:
            CLIErrorLine.text("could not lock the policy files; nothing was changed")
        default:
            CLIErrorLine.text("the policy history could not be written")
        }
    }
}

/// `rv policy reset-log --json`. `hash` is the document `r1` holds, or would.
struct PolicyResetLogRobotDocument: Equatable, Sendable, Codable {
    static let schemaName = "rv.policy.reset-log.v1"

    var schema = Self.schemaName
    var outcome: PolicyResetLogRun.Outcome
    var history: String
    var hash: String
    var ruleCount: Int

    init(_ preview: PolicyWorkspace.MachineLogReset, outcome: PolicyResetLogRun.Outcome) {
        self.outcome = outcome
        history = PolicyResetLogRun.word(preview.condition)
        hash = PolicyRevisionIdentity.hash(preview.document)
        ruleCount = preview.document.rules.count
    }

    enum CodingKeys: String, CodingKey {
        case schema
        case outcome
        case history
        case hash
        case ruleCount = "rule_count"
    }
}

/// The save commands' words for a revision log no save can write past.
enum PolicyLogRefusal {
    static let command = "rv policy reset-log"

    /// Ends the command when `error` is about the log; returns for any other.
    static func stop(on error: any Error) throws {
        let what: String
        switch error {
        case TypedRuleStoreError.logMissing: what = "the policy history is missing"
        case TypedRuleStoreError.logCorrupted: what = "the policy history failed verification"
        default: return
        }
        try CommandContext.fail(
            CLIErrorLine.text(
                "\(what), so rv can't save a rule; nothing was changed", label: "See it and start it over:",
                commands: [command]))
    }
}
