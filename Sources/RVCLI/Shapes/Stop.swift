import ArgumentParser
import Foundation
import RVHistory
import RVPolicy
import RVService

/// Why a command ended without doing what it was asked. A command throws it
/// as a value; `end()` puts it into words once, for a person or an agent.
struct Stop: Error, Equatable {
    /// Which kind of stop, for an agent: `reason` in its JSON line.
    enum Reason: String {
        case failed
        /// The command line is wrong.
        case usage
        /// Only the owner can do this.
        case needsOwner = "needs_owner"

        var exit: Int32 {
            switch self {
            case .failed: ExitStatus.stopped.rawValue
            case .usage: ExitStatus.usage.rawValue
            case .needsOwner: OwnerConfirmation.refusalExitCode
            }
        }
    }

    /// What happened. `end()` makes it one sentence.
    var what: String
    /// Why, and what was left alone.
    var why: [String] = []
    /// The line over `next`, which are the ways out.
    var label: String?
    var next: [String] = []
    var reason: Reason
    var exit: Int32

    /// `exit`: only for a command whose code is not its reason's.
    init(
        _ what: String, why: [String] = [], label: String? = nil, next: [String] = [],
        reason: Reason = .failed, exit: Int32? = nil
    ) {
        self.what = what
        self.why = why
        self.label = label
        self.next = next
        self.reason = reason
        self.exit = exit ?? reason.exit
    }

    /// The command line is wrong.
    static func usage(_ what: String, exit: Int32? = nil) -> Stop { Stop(what, reason: .usage, exit: exit) }

    static let homeMissing = Stop(CommandContext.homeMissingWhat)
}

/// What a command prints when it worked.
struct Reply: Equatable {
    var text: String

    init(_ text: String) {
        self.text = text
    }

    init(_ document: RobotDocument) throws(Stop) {
        do {
            text = try document.render() + "\n"
        } catch {
            throw Stop("could not write the JSON (\(error))")
        }
    }
}

extension Stop {
    /// Prints the stop once and ends with its code: one line of JSON for an
    /// agent, the one look's error for a person. `command`: the one that
    /// stopped, whose help page an agent is sent to.
    func end(_ command: (any ParsableCommand.Type)? = nil) throws -> Never {
        guard CLIProcess.stderrIsTTY() == false, AgentHostMarkers.underAnAgent(in: CLIProcess.environment()) else {
            try CommandContext.failError(what, label: label, commands: next, detail: why, exitCode: exit)
        }
        CommandContext.writeStderr(agentLine(command))
        throw ExitCode(exit)
    }

    /// The line `CLIErrorRender` gives an agent for a usage mistake, for
    /// every stop. As there, a wrong command line points at the help page.
    func agentLine(_ command: (any ParsableCommand.Type)? = nil) -> String {
        let help = reason == .usage ? command.flatMap(CLIErrorRender.helpCommand(for:)) : nil
        return CLIErrorRender.agentLine(
            reason: reason.rawValue, message: CLIErrorLine.sentence(what), why: why.map(CLIErrorLine.sentence),
            next: next.first ?? help, code: exit)
    }
}

extension Stop {
    /// A refusal every settings store shares, worded once; nil for an error
    /// that is not one of them.
    init?(settingsError error: any Error) {
        switch error {
        case let error as ConfigChangeUnrecorded:
            self.init(
                ConfigChangeRefusal.what(error), why: ConfigChangeRefusal.detail(error),
                reason: error.reason == .ownerNotAsked ? .needsOwner : .failed,
                exit: ConfigChangeRefusal.exitCode(error.reason))
        case OwnerConfigWriteError.unreadable:
            self.init(
                ConfigUnreadableRefusal.phrase, why: ConfigUnreadableRefusal.detail,
                exit: ConfigUnreadableRefusal.exitCode)
        default:
            return nil
        }
    }

    init(_ refused: OwnerConfirmation.Refused) {
        self.init(refused.message, label: refused.label, next: refused.commands, reason: .needsOwner)
    }

    init(_ refusal: OwnerGateRefusal, subject: OwnerGateRefusal.Subject) {
        self.init(
            refusal.headline(subject: subject),
            reason: refusal.exitCode == OwnerConfirmation.refusalExitCode ? .needsOwner : .failed,
            exit: refusal.exitCode)
    }
}
