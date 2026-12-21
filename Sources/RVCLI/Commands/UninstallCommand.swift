import ArgumentParser
import Foundation
import RVDomain
import RVPolicy
import RVTheme
import RVPresentation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct Uninstall: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "uninstall",
        abstract: "Remove rv's hooks, the rvd service and rv's binaries. Your secrets, MCP state and audit log stay unless --purge."
    )

    @Flag(name: .customLong("json"), help: "One line, no circles (same as --robot).")
    var json = false

    @Flag(name: .customLong("robot"), help: "One line, no circles.")
    var robot = false

    @Flag(name: .customLong("plain"), help: "Disable color.")
    var plain = false

    @Flag(name: .customLong("no-color"), help: "Disable color.")
    var noColor = false

    @Flag(name: .customLong("remove-models"), help: "Also delete the downloaded judge weights (~/.config/rv/models).")
    var removeModels = false

    @Flag(
        name: .customLong("purge"),
        help: "Also delete rv's data: the secret values it stored, ~/.config/rv (secrets, MCP state, audit log, judge weights), its logs and caches."
    )
    var purge = false

    func run() async throws {
        let started = Date()
        let resolved = CeremonyCLI.appearance(
            json: json,
            robot: robot,
            plain: plain,
            noColor: noColor
        )
        let palette: Palette? = if case .pretty(let palette) = resolved.appearance { palette } else { nil }
        let home = CLIProcess.home()
        let interactive = palette != nil && isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
        if let palette, let home {
            CommandContext.writeStdout(Self.question(home: home, ink: Ink(palette)))
        }
        // Uninstall sheds oversight (hooks, config, LaunchAgent): a
        // same-user agent must not run it unattended. One fresh
        // device-owner authentication, then the existing ceremony. With rvd
        // down, a local TTY-only confirmation stands in so the human is
        // never locked out of removing rv (DaemonDownOwnerConfirmation).
        let checkedBy: OwnerCheckedBy
        do {
            checkedBy = try await CLIOwnerAuth.requireAuthenticatedOrLocalWhenDaemonDown(
                reason: purge
                    ? "Authenticate to uninstall rv and delete its data and the secret values it stored."
                    : "Authenticate to uninstall rv (removes its hooks, config and background service).",
                action: .uninstall)
        } catch {
            let output = setupFailureOutput(.ownerAuthenticationRequired, command: .uninstall)
            try CeremonyCLI.emit(SetupOutcome(
                stdout: "", stderr: output.stderr, exitCode: output.exitCode))
        }
        if let palette {
            let ink = Ink(palette)
            CommandContext.writeStdout(ink.doneLine(Self.confirmedWords(checkedBy)) + "\n")
        }
        // A box still open: ask once (terminal only), default No.
        if let home {
            let boxes = UninstallBoxes.open(home: home)
            if boxes.isEmpty == false {
                let ink = Ink(palette ?? colorOffPalette)
                var text = "\n" + UninstallBoxes.warning(boxes, home: home.rawValue, ink: ink).joined(separator: "\n")
                guard interactive else {
                    CommandContext.writeStderr(text + "\n\n" + UninstallBoxes.refusal(ink: ink))
                    throw ExitCode(ExitStatus.stopped.rawValue)
                }
                text += " \(ink.detail("· stop it anyway?")) [y/N] "
                CommandContext.writeStdout(text)
                let answer = (readLine() ?? "").trimmingCharacters(in: .whitespaces).lowercased()
                guard answer == "y" || answer == "yes" else {
                    CommandContext.writeStdout("\n" + UninstallBoxes.refusal(ink: ink))
                    throw ExitCode(ExitStatus.stopped.rawValue)
                }
                CommandContext.writeStdout("\n")
                var steps = InkSteps.stdout(palette: palette ?? colorOffPalette)
                let words = boxes.count == 1 ? "1 box" : "\(boxes.count) boxes"
                let closed = steps.step("Stopping \(words)", { UninstallBoxes.close(boxes) }, end: { closed, seconds in
                    closed ? .done("Stopped \(words)", detail: Ink.timing(seconds)) : .stopped("Couldn't stop it, so nothing was removed")
                })
                guard closed else {
                    CommandContext.writeStdout(ink.hint("Bring it home, then try again:", command: "rv box done") + "\n")
                    throw ExitCode(ExitStatus.stopped.rawValue)
                }
            }
        }
        if palette != nil { CommandContext.writeStdout("\n") }
        var ask: (@Sendable () -> Bool)?
        if interactive { ask = { Uninstall.askDelete() } }
        let outcome = SetupFlow.live().run(
            SetupIntent(
                kind: .uninstall,
                appearance: resolved.appearance,
                animate: resolved.animate,
                removeModels: removeModels,
                purge: purge,
                askDelete: ask,
                startedAt: started
            ),
            clock: LiveSetupCeremonyClock(),
            write: CeremonyCLI.stdoutWriter()
        )
        try CeremonyCLI.emit(outcome)
    }

    /// `Remove rv from this Mac?` and what that means, before the owner check.
    static func question(home: HomeDirectory, ink: Ink) -> String {
        let layout = OwnedPaths(home: home)
        let pathEntries = (CLIProcess.environment()["PATH"] ?? "").split(separator: ":").map(String.init)
        let guarded = (try? HostAdapterInstallation.inspect(paths: layout, pathEntries: pathEntries, fileManager: .default))
            .map { snapshot in HookHost.setupSlotOrder.filter { snapshot.state(for: $0) == .wired }.count } ?? 0
        let agents = guarded == 0 ? "your agents" : SetupScreenWords.agents(guarded)
        return """
            Remove rv from \(SetupScreenWords.machine)?
              \(ink.detail("Takes rv off \(agents), stops rvd and deletes rv."))
              \(ink.detail("Your keys and undo history stay unless you say."))


            """
    }

    /// `Confirmed with Touch ID` on a Mac through rvd; rvd down, the
    /// terminal confirmation stood in.
    static func confirmedWords(_ checkedBy: OwnerCheckedBy) -> String {
        switch checkedBy {
        case .daemon:
#if os(macOS)
            "Confirmed with Touch ID"
#else
            "Confirmed it's you"
#endif
        case .localConfirmation:
            "Confirmed it's you"
        }
    }

    /// `Delete these too? [y/N]`: only `y` deletes.
    static func askDelete() -> Bool {
        CommandContext.writeStdout("Delete these too? [y/N] ")
        let answer = (readLine() ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        return answer == "y" || answer == "yes"
    }

    static func helpText() -> String {
        HelpDispatch.text(.uninstall, palette: colorOffPalette)
    }
}
