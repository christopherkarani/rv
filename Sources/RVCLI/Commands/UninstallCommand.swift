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
        // The opener (bold pass B6): the header, what rv did, one grey
        // pause line, then Touch ID. The header's right side becomes the
        // count once the steps start (`UninstallScreen`).
        var opener: InkSteps?
        var opened: UninstallOpened?
        if let palette, let home {
            var steps = InkSteps.stdout(palette: palette)
            steps.margin = "  "
            let ink = Ink(palette)
            let layout = OwnedPaths(home: home)
            let opening = UninstallOpening.read(layout: layout, now: started)
            let width = Self.width(columns: steps.columns)
            steps.line(UninstallScreen.header(right: opening.headerRight(), ink: ink, width: width))
            steps.line()
            if let stats = opening.statsLine(now: started, ink: ink) {
                steps.line(steps.margin + stats, pause: 500_000_000)
            }
            steps.line(steps.margin + ink.detail(UninstallOpening.pauseLine) + ink.command(UninstallOpening.pauseCommand)
                + ink.detail(UninstallOpening.pauseTail), pause: 900_000_000)
            steps.line()
            opener = steps
            opened = UninstallOpened(
                headerRowsAbove: 0, headerRight: opening.headerRight(), since: opening.since, width: width)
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
                    ? "uninstall rv and delete its data and kept keys"
                    : "uninstall rv",
                action: .uninstall,
                beforeDaemonAsk: { opener?.begin(Self.waitingWords) }
            ).by
        } catch {
            opener?.abandon()
            let output = setupFailureOutput(.ownerAuthenticationRequired, command: .uninstall)
            try CeremonyCLI.emit(SetupOutcome(
                stdout: "", stderr: output.stderr, exitCode: output.exitCode))
        }
        if var steps = opener {
            let words = Self.confirmedWords(checkedBy)
            steps.finish(minimum: 400_000_000) { .done(UninstallScreen.column(words), detail: Ink.worthTiming($0)) }
            opener = steps
        }
        // A box an agent works in now: ask once (terminal only), default No.
        // Boxes nothing works in, and parked folders, come home on their own.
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
                let closed = steps.step("Stopping \(words)", { UninstallBoxes.close(boxes, home: home) }, end: { closed, seconds in
                    closed ? .done("Stopped \(words)", detail: Ink.worthTiming(seconds)) : .stopped("Couldn't stop it, so nothing was removed")
                })
                guard closed else {
                    CommandContext.writeStdout(ink.hint("Bring it home, then try again:", command: "rv box done") + "\n")
                    throw ExitCode(ExitStatus.stopped.rawValue)
                }
                if var o = opener { o.line(); o.line(); opener = o }
            }
        }
        if let steps = opener {
            opened?.headerRowsAbove = steps.rowsWritten
        }
        var ask: (@Sendable () -> Bool)?
        var reason: (@Sendable () -> Int?)?
        if interactive {
            let ink = Ink(palette ?? colorOffPalette)
            ask = { Uninstall.askDelete(ink: ink) }
            if AgentHostMarkers.underAnAgent(in: CLIProcess.environment()) == false { reason = { Uninstall.askReason(ink: ink) } }
        }
        let outcome = SetupFlow.live().run(
            SetupIntent(
                kind: .uninstall,
                appearance: resolved.appearance,
                animate: resolved.animate,
                removeModels: removeModels,
                purge: purge,
                askDelete: ask,
                askReason: reason,
                uninstallOpened: opened,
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

    /// `? Delete these too? (y/N)`: only `y` deletes.
    static func askDelete(ink: Ink) -> Bool {
        CommandContext.writeStdout("\(ink.command("?")) Delete these too? \(ink.detail("(y/N)")) ")
        let answer = (readLine() ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        return answer == "y" || answer == "yes"
    }

    /// `? What made you leave?` and one key: 1 to 4, Enter (or anything
    /// else) skips. The key is read raw, so no Enter is needed after it.
    static func askReason(ink: Ink) -> Int? {
        CommandContext.writeStdout(UninstallScreen.reasonQuestion(ink: ink))
        let key = Self.readOneKey()
        // The question's two lines give way to the answer's.
        CommandContext.writeStdout("\r\u{1B}[2K\u{1B}[1A\r\u{1B}[2K\(ink.command("?")) What made you leave?\n")
        guard let key, let digit = Int(String(key)), (1...4).contains(digit) else { return nil }
        return digit
    }

    /// One byte from the terminal, without waiting for Enter or echoing it.
    static func readOneKey() -> Character? {
        var saved = termios()
        guard tcgetattr(STDIN_FILENO, &saved) == 0 else { return nil }
        var raw = saved
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO)
        _ = tcsetattr(STDIN_FILENO, TCSANOW, &raw)
        defer { _ = tcsetattr(STDIN_FILENO, TCSANOW, &saved) }
        var byte: UInt8 = 0
        guard read(STDIN_FILENO, &byte, 1) == 1 else { return nil }
        return Character(UnicodeScalar(byte))
    }

    static var waitingWords: String {
#if os(macOS)
        "Waiting for Touch ID"
#else
        "Waiting for you"
#endif
    }

    /// The width right-aligned text lines up to: the page's 66 columns,
    /// or the terminal's when it is narrower.
    static func width(columns: Int) -> Int {
        guard columns > 0 else { return 66 }
        return max(40, min(columns - 2, 66))
    }

    static func helpText() -> String {
        HelpDispatch.text(.uninstall, palette: colorOffPalette)
    }
}
