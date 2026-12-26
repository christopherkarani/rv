import Foundation
import RVDomain
import RVIPC

/// The owner's password on its way to rvd, for an answer rvd holds until
/// the owner check passed (`rv proposals`, `rv box approve`).
enum OwnerPasswordProof {
    /// Linux: the owner's login password, read from the terminal for rvd
    /// to check. macOS: none (rvd shows its own prompt). A test context
    /// reads no terminal and sends none; rvd's check still decides.
    ///
    /// `action` is what the prompt names (`approve p-21`), `fingerprint`
    /// the start of what it is bound to.
    static func read(_ action: String, fingerprint: String) throws -> OwnerProof? {
        #if canImport(LocalAuthentication)
        return nil
        #else
        if CLIProcess.context != nil { return nil }
        if let locked = OwnerConfirmation.refusalIfAccountLocked() {
            try CommandContext.failError(
                "\(action) was not done: \(locked)", exitCode: OwnerConfirmation.refusalExitCode)
        }
        guard let password = OwnerConfirmation.ownerPasswordForRvd(
            prompt: "\(CLIErrorLine.sentence(action).dropLast()) [\(fingerprint)]\nPassword for \(UserName.current ?? "your account"): ")
        else {
            try CommandContext.failError(
                "\(action) needs your login password, typed in your own terminal",
                exitCode: OwnerConfirmation.refusalExitCode)
        }
        return OwnerProof(password: password)
        #endif
    }

    /// rvd's owner check said no (a wrong password, a cancelled prompt).
    static func fail(_ reply: ConfirmOwnerActionReply?, summary: String) throws -> Never {
        do {
            try OwnerConfirmation.accept(
                .success(reply ?? ConfirmOwnerActionReply(outcome: .declined)), summary: summary)
        } catch let refused as OwnerConfirmation.Refused {
            try CommandContext.fail(refused.text, exitCode: OwnerConfirmation.refusalExitCode)
        }
        try CommandContext.failError("\(summary) was not approved", exitCode: OwnerConfirmation.refusalExitCode)
    }
}
