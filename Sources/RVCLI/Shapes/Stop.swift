import ArgumentParser
import Foundation
import RVHistory
import RVPolicy
import RVService

/// Why a command ended without doing what it was asked. A command throws it
/// as a value; `end()` puts it into words once, for a person or an agent.
struct Stop: Error, Equatable {
    /// What happened. `end()` makes it one sentence.
    var what: String
    /// Why, and what was left alone.
    var why: [String] = []
    /// The line over `next`, which are the ways out.
    var label: String?
    var next: [String] = []
    /// The next step is the owner's, not an agent's.
    var needsOwner = false
    var exit: Int32 = ExitStatus.stopped.rawValue

    init(
        _ what: String, why: [String] = [], label: String? = nil, next: [String] = [],
        needsOwner: Bool = false, exit: Int32 = ExitStatus.stopped.rawValue
    ) {
        self.what = what
        self.why = why
        self.label = label
        self.next = next
        self.needsOwner = needsOwner
        self.exit = exit
    }

    /// The command line is wrong.
    static func usage(_ what: String) -> Stop { Stop(what, exit: ExitStatus.usage.rawValue) }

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
    /// agent, the one look's error for a person.
    func end() throws -> Never {
        guard CLIProcess.stderrIsTTY() == false, AgentHostMarkers.underAnAgent(in: CLIProcess.environment()) else {
            try CommandContext.failError(what, label: label, commands: next, detail: why, exitCode: exit)
        }
        CommandContext.writeStderr(agentLine)
        throw ExitCode(exit)
    }

    /// The line `CLIErrorRender` gives an agent for a usage mistake, for
    /// every stop.
    var agentLine: String {
        let reason = exit == ExitStatus.usage.rawValue ? "usage" : needsOwner ? "needs_owner" : "failed"
        return CLIErrorRender.agentLine(
            reason: reason, message: CLIErrorLine.sentence(what), why: why.map(CLIErrorLine.sentence),
            next: next.first, needsYou: needsOwner, code: exit)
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
                needsOwner: error.reason == .ownerNotAsked, exit: ConfigChangeRefusal.exitCode(error.reason))
        case OwnerConfigWriteError.unreadable:
            self.init(
                ConfigUnreadableRefusal.phrase, why: ConfigUnreadableRefusal.detail,
                exit: ConfigUnreadableRefusal.exitCode)
        default:
            return nil
        }
    }

    init(_ refused: OwnerConfirmation.Refused) {
        self.init(
            refused.message, label: refused.label, next: refused.commands, needsOwner: true,
            exit: OwnerConfirmation.refusalExitCode)
    }
}
