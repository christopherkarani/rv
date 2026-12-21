import Foundation
import RVDomain
import RVPolicy
import RVService
import RVTheme

/// One redeem's result: the flipped row, whether rvd restarted since the
/// last attest, and, for `rv unlock CODE --always`, the repo rvd saved the
/// exception in (nil when it saved none) and how long the write took.
struct Redeemed: Sendable, Equatable {
    var row: AllowOnceListRow
    var epochChanged: Bool
    var alwaysRepo: String? = nil
    var alwaysSeconds: Double? = nil
    var alwaysCommand: String? = nil
}

/// `rv unlock CODE --always`: the once-unlock plus an exception for that
/// exact command in the repository the stop came from.
///
/// The CLI refuses what it can see before any prompt (the stop's rule, and
/// a stop outside a git repository); rvd checks again from its own memory
/// of the code and writes the exception itself (`AlwaysAllowRedeem`), so
/// nothing here decides what is allowed. Owner only: the same TTY, robot
/// and owner checks as `rv unlock CODE`, and an agent running it meets
/// rv's self-protection stop first.
enum AlwaysAllowCLI {
    struct Refused: Error, Equatable {
        let refusal: AlwaysAllowRefusal
    }

    /// The stop's repo root, or `Refused`.
    static func precheck(_ row: AllowOnceListRow, home: HomeDirectory) throws -> String {
        if let rule = row.ruleID, let refused = AlwaysAllowRefusal.refusal(for: rule) {
            throw Refused(refusal: refused)
        }
        guard let repo = AlwaysAllowScope.repositoryRoot(of: row.cwd, home: home.rawValue) else {
            throw Refused(refusal: .noRepo)
        }
        return repo
    }

    /// `✕ No always for this one: it loses work. Once: rv unlock 7f3a2c`.
    static func refusedLine(_ refusal: AlwaysAllowRefusal, code: String, ink: Ink) -> String {
        "\(ink.stopped) \(refusal.line(code: code))\n"
    }

    /// `✓ Always allowed in ~/code/app: rm -rf ~/.cache/pnpm`.
    static func savedWords(repo: String, command: String, home: HomeDirectory?) -> String {
        "Always allowed in \(AlwaysAllowScope.shown(repo, home: home?.rawValue)): \(DisplayedText.field(command))"
    }

    /// The command as shown: redacted, so a key in it never reaches the
    /// screen.
    static func shown(_ command: String) -> String {
        CommandLineRedaction.redact(command)
    }

    /// The command that takes it back: `rv allowlist remove '<command>'`.
    /// When the command cannot be shown whole (it held a secret, or rvd
    /// did not say), the list is where to find it.
    static func takeBack(command: String?) -> String {
        guard let command, command.isEmpty == false, shown(command) == command, command.contains("\n") == false
        else { return "rv allowlist list" }
        return "rv allowlist remove \(shellWord(command))"
    }

    /// `command` as one shell word.
    static func shellWord(_ text: String) -> String {
        let plain = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._/:=@%+,".unicodeScalars)
        if text.isEmpty == false, text.unicodeScalars.allSatisfy(plain.contains) { return text }
        return "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// rvd planted the once grant but saved no exception: an rvd older than
    /// this rv (it ignores `--always`).
    static let olderServiceLine =
        "Allowed once only: rvd saved no always (an older rvd still running after an upgrade?). Run rv service restart, then rv unlock --always on the next stop"
}

/// `rv unlock CODE --always` at the owner's terminal, in rv ink:
///
///     ✓ Touch ID [1.1s]
///     ✓ Always allowed in ~/code/app: rm -rf ~/.cache/pnpm [0.1s]
///       take it back: rv allowlist remove 'rm -rf ~/.cache/pnpm'
///
/// A refusal is one `✕` line on stderr and a nonzero exit, with nothing
/// prompted, saved or planted.
enum AlwaysAllowRun {
    static let refusedExitCode: Int32 = 2

    static func run(code: String, ctx: CommandContext, now: Date = Date(), client: ServiceClient? = nil) async throws {
        let home = try ctx.requireHome()
        let store = AllowOnceCLI.store(home: home)
        let ink = Ink(ctx.appearance.palette)
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Refuse what the CLI can see before the notice and the spinner.
        if allowsInteractiveAllowOnce(ctx.tty), ctx.explicitRobot == false,
           let peeked = await store.validatePending(code: code, now: now) {
            do {
                _ = try AlwaysAllowCLI.precheck(peeked.row, home: home)
            } catch let refused as AlwaysAllowCLI.Refused {
                try ctx.fail(AlwaysAllowCLI.refusedLine(refused.refusal, code: normalized, ink: ink), exitCode: refusedExitCode)
            }
            #if canImport(LocalAuthentication)
            if CLIProcess.context == nil {
                CommandContext.writeStderr(CLIOwnerAuth.redeemPromptNotice(code: normalized) + "\n")
            }
            #endif
        }
        var steps = InkSteps(palette: ctx.appearance.palette, animate: animates(ctx), write: { ctx.writeStdout($0) })
        steps.begin(OwnerAuthWording.short)
        let redeemed: Redeemed
        do {
            redeemed = try await AllowOnceCLI.redeem(
                code: code, tty: ctx.tty, robot: ctx.explicitRobot, store: store, now: now, always: home,
                client: client)
        } catch let refused as AlwaysAllowCLI.Refused {
            steps.abandon()
            try ctx.fail(AlwaysAllowCLI.refusedLine(refused.refusal, code: normalized, ink: ink), exitCode: refusedExitCode)
        } catch {
            steps.abandon()
            try failRedeem(error, ctx: ctx)
        }
        steps.finish { .done(OwnerAuthWording.short, detail: Ink.timing($0)) }
        if redeemed.epochChanged {
            ctx.writeStderr("rv allow-once: note: RV service restarted; approvals from before the restart were invalidated\n")
        }
        guard let repo = redeemed.alwaysRepo else {
            try ctx.fail("\(ink.stopped) \(AlwaysAllowCLI.olderServiceLine)\n", exitCode: 1)
        }
        let command = redeemed.alwaysCommand.map(AlwaysAllowCLI.shown) ?? redeemed.row.commandRedacted
        steps.begin("Saving the rule")
        steps.finish { _ in
            .done(
                AlwaysAllowCLI.savedWords(repo: repo, command: command, home: home),
                detail: Ink.timing(redeemed.alwaysSeconds ?? 0))
        }
        steps.line("  \(ink.detail("take it back:")) \(ink.command(AlwaysAllowCLI.takeBack(command: redeemed.alwaysCommand)))")
    }

    /// Motion only for a person at a real terminal, and only where rvd
    /// prompts itself: on Linux the password is read from this terminal,
    /// which a spinner would draw over.
    private static func animates(_ ctx: CommandContext) -> Bool {
        #if canImport(LocalAuthentication)
        guard CLIProcess.context == nil else { return false }
        return InkMotion.allowed(environment: CLIProcess.environment(), isTerminal: CLIProcess.stdoutIsTTY())
        #else
        return false
        #endif
    }

    /// The same refusals `rv unlock CODE` prints.
    private static func failRedeem(_ error: any Error, ctx: CommandContext) throws -> Never {
        switch error {
        case AllowOnceError.unknownCode, AllowOnceError.expired, AllowOnceError.alreadySpent:
            try ctx.fail("rv allow-once: code not redeemable\n", exitCode: 2)
        case AllowOnceAttestError.serviceUnavailable:
            try ctx.fail(
                "rv allow-once: RV service unavailable; nothing was saved or allowed (code stays live, retry later)\n",
                exitCode: 2)
        case AllowOnceAttestError.serviceDenied:
            try ctx.fail(
                "rv allow-once: rvd refused this request (it could not identify the caller); nothing was allowed\n",
                exitCode: 2)
        default:
            try ctx.failOwnerGate(error, command: "allow-once", subject: .grant)
        }
    }
}
