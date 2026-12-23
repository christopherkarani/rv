#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVHistory

/// A gate change refused at the write (`ConfigChangeUnrecorded`): the audit
/// log could not record it, or nobody approved it. Its own line and exit
/// code, never "could not write config" or "store unavailable".
enum ConfigChangeRefusal {
    /// sysexits(3) EX_IOERR for a log that cannot record, EX_NOPERM (the
    /// owner check's own code) for a change nobody approved; other gate
    /// refusals exit 2.
    static func exitCode(_ reason: ConfigChangeUnrecorded.Reason) -> Int32 {
        switch reason {
        case .logUnavailable: EX_IOERR
        case .ownerNotAsked: OwnerConfirmation.refusalExitCode
        }
    }

    /// What happened, for a person: the change named, nothing made.
    static func what(_ error: ConfigChangeUnrecorded) -> String {
        switch error.reason {
        case .logUnavailable: "the audit log could not record the \(error.subject) change, so it was not made"
        case .ownerNotAsked: "the \(error.subject) change needs the owner, who was not asked, so it was not made"
        }
    }

    /// The reason alone, after words of the caller's own.
    static func why(_ reason: ConfigChangeUnrecorded.Reason) -> String {
        switch reason {
        case .logUnavailable: "the audit log could not record it"
        case .ownerNotAsked: "that needs the owner, who was not asked"
        }
    }

    static func detail(_ error: ConfigChangeUnrecorded) -> [String] {
        switch error.reason {
        case .logUnavailable: ["check that audit.jsonl in the rv config directory is writable"]
        case .ownerNotAsked: ["run the command yourself in a terminal"]
        }
    }

    /// The one look's error (docs/cli-style.md#errors). `command` is the
    /// command that refused; the screen it ends already names it.
    static func message(command: String, _ error: ConfigChangeUnrecorded) -> String {
        CLIErrorLine.text(what(error), detail: detail(error))
    }

    /// Writes the line and throws its exit code.
    static func fail(command: String, _ error: ConfigChangeUnrecorded) throws -> Never {
        try CommandContext.fail(message(command: command, error), exitCode: exitCode(error.reason))
    }
}
