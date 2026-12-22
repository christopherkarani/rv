import Foundation
import RVDomain
import RVPolicy
import RVTheme
import RVPresentation

/// The owner steps every key change takes (`rv secrets edit`, `rv keys
/// forget`, its undo): the same gate as `rv setup keys` (a terminal the
/// person is at, no agent's markers in the environment), then the owner
/// check (Touch ID or the password at rvd's prompt on macOS, the login
/// password checked by rvd on Linux). The hook guard stops an agent first
/// (`SelfProtectionGuard`); this is the CLI's own check behind it.
struct KeyOwnerSteps {
    var terminal: KeysTerminal
    var style: KeysPromptStyle
    var environment: [String: String]
    /// The owner check; returns how the owner was checked, for the
    /// change's audit event (`authorized_by`).
    var confirmOwner: (String) async throws -> String

    static func live(environment: [String: String]) -> KeyOwnerSteps {
        KeyOwnerSteps(
            terminal: .current(), style: .platform, environment: environment,
            confirmOwner: { try await OwnerConfirmation.check($0) })
    }

    var gate: KeysGate {
        KeysGate.decide(interactive: terminal.isInteractive(), agents: AgentHostMarkers.callingHosts(in: environment))
    }

    enum Answer: Equatable {
        /// How the owner was checked: bind it as `ConfigChangeAudit.authorization` around the write.
        case approved(authorization: String)
        /// A no at the question, no answer, a cancelled sheet or a refused password.
        case declined
    }

    /// Asks the owner to approve `summary`. Linux asks `question` first
    /// (Enter is yes) and says `password · ✓` after; macOS shows only the
    /// Touch ID sheet and claims no method. A refusal's reason goes to stderr.
    func approve(question: String, summary: String) async -> Answer {
        if style.asksFirst {
            CommandContext.writeStdout(question)
            let answer = terminal.readAnswer()?.trimmingCharacters(in: .whitespaces).lowercased()
            guard let answer, answer.isEmpty || answer == "y" || answer == "yes" else { return .declined }
        }
        let authorization: String
        do {
            authorization = try await confirmOwner(UserPresence.ownerSummary(summary))
        } catch {
            CommandContext.writeStderr(OwnerConfirmation.refusalText(error))
            return .declined
        }
        if let approved = style.approvedLine { CommandContext.writeStdout(approved) }
        return .approved(authorization: authorization)
    }

    /// The owner check as a step of its own: `⠋ Waiting for Touch ID…`,
    /// then `✓ Touch ID`. Linux types the password on this terminal, so
    /// nothing spins over the prompt. `summary` ends the sheet's sentence:
    /// `remove your Stripe key`. Nil when the owner did not approve.
    static func touch(
        _ summary: String, steps: inout InkSteps, confirm: @Sendable (String) async throws -> String
    ) async -> String? {
        if style.asksFirst == false { steps.begin("Waiting for \(OwnerAuthWording.short)") }
        do {
            let how = try await confirm(UserPresence.ownerSummary(summary))
            steps.finish { _ in .done(OwnerAuthWording.short) }
            return how
        } catch {
            steps.finish { _ in .stopped(why(error)) }
            if let command = repair(error) { steps.line("    " + steps.ink.hint("Find out why:", command: command)) }
            return nil
        }
    }

    /// Said no, or never got to be asked: a person can only fix the second.
    static func why(_ error: any Error) -> String {
        repair(error) == nil ? "Not approved. Nothing changed." : "rv's service couldn't ask you. Nothing changed."
    }

    static func repair(_ error: any Error) -> String? { (error as? OwnerConfirmation.Refused)?.commands.first }

    private static let style = KeysPromptStyle.platform
}

enum KeyOwnerGate {
    /// Why `command` will not run here. Nothing was changed.
    static func refusal(_ gate: KeysGate, command: String) -> String? {
        switch gate {
        case .open, .automation: nil
        case .noTerminal:
            "\(CommandVocabulary.Glyph.stopped.rawValue) \(command) needs you at a terminal. Nothing changed.\n"
        case .agent(let host):
            "\(CommandVocabulary.Glyph.stopped.rawValue) \(command) runs only in your own terminal, "
                + "not inside \(host.displayName). Nothing changed.\n"
        }
    }

    static let nothingChanged = "  Nothing changed.\n"
}
