import ArgumentParser
import Foundation
import RVDomain
import RVMCP
import RVPolicy
import RVPresentation
import RVService
import RVTheme

struct Setup: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "setup",
        abstract: "Wire rv-owned host hooks and the rvd service (LaunchAgent on macOS, systemd user unit on Linux).",
        subcommands: [SetupKeys.self]
    )

    @Flag(name: .customLong("json"), help: "One rv.setup.v1 JSON document (same as --robot).")
    var json = false

    @Flag(name: .customLong("robot"), help: "One rv.setup.v1 JSON document.")
    var robot = false

    @Flag(name: .customLong("plain"), help: "Disable color.")
    var plain = false

    @Flag(name: .customLong("no-color"), help: "Human output without color, even when piped.")
    var noColor = false

    @Flag(name: .customLong("force"), help: "Replace occupied owned hooks (backs up to *.bak).")
    var force = false

    /// Watch mode is gone (0.4.0): kept so old scripts and install.sh's
    /// `RV_INSTALL_MODE=observe` still run; setup installs in the one
    /// posture and says so.
    @Flag(name: .customLong("observe"), help: .hidden)
    var observe = false

    @Flag(name: .customLong("dry-run"), help: "Print what setup would write, and write nothing.")
    var dryRun = false

    @Flag(name: .customLong("details"), help: "Every agent rv knows and whether rv guards it. Changes nothing.")
    var details = false

    @Flag(name: .customLong("background"), help: .hidden)
    var background = false

    func validate() throws {
        if dryRun && (json || robot) {
            throw ValidationError("--dry-run prints text only; drop --json/--robot")
        }
        if background && (json || robot || dryRun || force || observe || details) {
            throw ValidationError("--background takes no other flag")
        }
        if details && (json || robot || dryRun || force || observe) {
            throw ValidationError("--details only shows each agent; use it on its own")
        }
    }

    func run() async throws {
        if background {
            // The agent watch's run: no output, never --force (`AgentWatch`).
            guard let env = SetupEnvironment.live() else { throw ExitCode(1) }
            throw ExitCode(SetupRun.background(env).exitCode)
        }
        if details {
            guard let env = SetupEnvironment.live() else {
                try CommandContext.failHomeMissing(command: "setup")
            }
            let resolved = CeremonyCLI.appearance(json: false, robot: false, plain: plain, noColor: noColor)
            let palette: Palette = if case .pretty(let palette) = resolved.appearance { palette } else { colorOffPalette }
            do {
                CommandContext.writeStdout(try SetupDetails.live(env: env, palette: palette))
            } catch {
                try CeremonyCLI.emit(SetupRun.failureOutcome(
                    stderr: setupFailureOutput(error, command: .setup).stderr, exitCode: EX_SOFTWARE, json: false))
            }
            return
        }
        if dryRun {
            // The same read-only inspection setup plans from; nothing is
            // written and nothing is started.
            guard var env = SetupEnvironment.live() else {
                try CommandContext.failHomeMissing(command: "setup")
            }
            let paths = OwnedPaths(home: env.home)
            let (snapshot, plan) = try SetupRun.workPlan(
                env: &env, layout: paths, files: FileOps(fileManager: env.fileManager), force: force)
            let palette = CeremonyCLI.appearance(json: false, robot: false, plain: plain, noColor: noColor).appearance.palette
            CommandContext.writeStdout(SetupDryRun.text(
                snapshot: snapshot, plan: plan, paths: paths, rvdPath: env.rvdPath,
                managesService: env.managesService, force: force, observe: observe,
                ink: Ink(palette), width: terminalColumns(isTerminal: CLIProcess.stdoutIsTTY())))
            return
        }
        // Step 8B P9: one-click install. `rv setup` only writes rv-owned
        // hooks, the LaunchAgent, and config — it adds oversight and cannot
        // manufacture ALLOW — so it runs without device-owner
        // authentication. The dangerous direction is `rv uninstall` (sheds
        // oversight), which is LA-gated in UninstallCommand. `--observe`
        // no longer loosens anything: watch mode is gone.
        let resolved = CeremonyCLI.appearance(
            json: json,
            robot: robot,
            plain: plain,
            noColor: noColor
        )
        let fromInstall = SetupCeremonyKind.fromInstallEnvironment() != .setup
        let outcome = await setupOutcome(
            intent: SetupIntent(
                kind: .install,
                force: force,
                appearance: resolved.appearance,
                animate: resolved.animate,
                ceremonyKind: .fromInstallEnvironment(),
                observe: observe,
                installStartedAt: InstallStart.fromEnvironment(),
                json: json || robot
            ),
            clock: LiveSetupCeremonyClock(),
            write: CeremonyCLI.stdoutWriter(),
            mcpHint: fromInstall ? { _ in nil } : Setup.liveMCPHint
        )
        // At a terminal, a good `rv setup` ends with the keys step: the keys
        // agents can read, by name, and one question. Robot and piped
        // output, and an agent's run, never see it (`KeysGate`). An
        // install asks nothing (bold pass B3): its screen ends on a
        // `Found` line with `rv setup keys` instead.
        if outcome.exitCode == 0, json == false, robot == false, fromInstall == false,
            case .pretty(let palette) = resolved.appearance, let home = CLIProcess.home()
        {
            CeremonyCLI.write(outcome)
            _ = await SetupKeysRun.run(
                .afterSetup, home: home, environment: CLIProcess.environment(), secrets: .live(home: home),
                palette: palette)
            throw ExitCode(outcome.exitCode)
        }
        try CeremonyCLI.emit(outcome)
    }

    /// The setup flow, without emitting: tests assert the outcome fields
    /// directly instead of capturing fds, which deadlocks under parallel
    /// test execution. `SetupFlow` runs the blocking flow off the pool.
    func setupOutcome(
        intent: SetupIntent,
        clock: LiveSetupCeremonyClock,
        write: @escaping @Sendable (String) -> Void,
        flow: SetupFlow = .live(),
        probeService: (HomeDirectory) async -> Bool = Setup.liveServiceProbe,
        authenticate: () async throws -> Void = {},
        mcpHint: (HomeDirectory) -> String? = { _ in nil }
    ) async -> SetupOutcome {
        var outcome = await flow.run(intent, clock: clock, write: write, authenticate: authenticate)
        await appendHookServiceWarningIfNeeded(to: &outcome, probeService: probeService)
        // Zero-setup MCP: after a green setup, say how many MCP servers the
        // agents have outside rv, and the one command that brings them in.
        if outcome.exitCode == 0, intent.json == false, let home = CLIProcess.home(), let hint = mcpHint(home) {
            if outcome.stderr.isEmpty == false, outcome.stderr.hasSuffix("\n") == false { outcome.stderr += "\n" }
            outcome.stderr += hint + "\n"
        }
        return outcome
    }

    /// The `rv mcp add` hint for this home (`MCPAdoptRun.setupHint`).
    static func liveMCPHint(home: HomeDirectory) -> String? {
        MCPAdoptRun.setupHint(
            environment: .live(home: home), project: MCPRun.projectURL(nil), rvExecutable: MCPExecutable.currentPath())
    }

    /// Liveness of the service the installed hooks talk to, over the same
    /// door they use (XPC on macOS, rvd's Unix socket on Linux), so a setup
    /// that wired hooks to a daemon that is not answering says so instead of
    /// a bare "Setup complete".
    static func liveServiceProbe(home: HomeDirectory) async -> Bool {
        await ServiceClient.probing(home: home).verifyHookService()
    }

    /// After a green setup, a wired slot with a dead service blocks or prompts
    /// on every command. Say so on stderr (robot stdout stays parseable) instead of
    /// leaving the user to discover it one blocked command at a time.
    private func appendHookServiceWarningIfNeeded(
        to outcome: inout SetupOutcome,
        probeService: (HomeDirectory) async -> Bool
    ) async {
        guard outcome.exitCode == 0 else { return }
        guard let home = CLIProcess.home() else { return }
        guard hasWiredHosts(home: home) else { return }
        let serviceUp = await probeService(home)
        guard SetupServiceWarning.needed(hasWiredHosts: true, serviceUp: serviceUp) else { return }
        if outcome.stderr.isEmpty == false, outcome.stderr.hasSuffix("\n") == false {
            outcome.stderr += "\n"
        }
        let config = GuardConfig.read(home: home)
        let text = if ObservingState.current(home: home).isMachineWide {
            SetupServiceWarning.observeText
        } else if let pause = config.activePause(at: Date()) {
            SetupServiceWarning.pausedText(until: pause.until)
        } else {
            SetupServiceWarning.text
        }
        outcome.stderr += text + "\n"
    }

    private func hasWiredHosts(home: HomeDirectory) -> Bool {
        let pathEntries = (CLIProcess.environment()["PATH"] ?? "").split(separator: ":").map(String.init)
        guard let snapshot = try? HostAdapterInstallation.inspect(
            paths: OwnedPaths(home: home),
            pathEntries: pathEntries,
            fileManager: .default
        ) else { return false }
        return HookHost.setupSlotOrder.contains { host in
            if case .wired = snapshot.installation(for: host) { return true }
            return false
        }
    }

    static func helpText() -> String {
        HelpDispatch.text(.setup, palette: colorOffPalette)
    }
}

/// Post-setup service warning: hooks without a reachable daemon block or
/// prompt on every command, so a green setup with a down service must say so.
enum SetupServiceWarning {
    static let text =
        "Warning: the RV background service (rvd) is not answering. Installed hooks will block or prompt on every command until it is up. Run `rv doctor`."
    /// Under observe a missing daemon makes hooks step aside instead.
    static let observeText =
        "Warning: the RV background service (rvd) is not answering. In observe mode hooks let commands run unchecked and unlogged while it is down (a slow rvd still prompts). Run `rv doctor`."

    /// Paused, rv is watching, but a missing daemon does not honour the
    /// pause: hooks fall back to the stored modes and block or prompt.
    static func pausedText(until: Date, timeZone: TimeZone = .current) -> String {
        "Warning: the RV background service (rvd) is not answering. rv is paused (watching) until "
            + "\(ClockText.hourMinute(until, timeZone: timeZone)), but while rvd is down installed hooks "
            + "block or prompt on every command. Run `rv doctor`."
    }

    static func needed(hasWiredHosts: Bool, serviceUp: Bool) -> Bool {
        hasWiredHosts && serviceUp == false
    }
}

extension SetupCeremonyKind {
    /// install.sh's hand-off (`RV_FROM_INSTALL`): `1` fresh, `upgrade`
    /// (from `RV_INSTALL_FROM_VERSION`), `repair` (same version again),
    /// `rollback` (the old version put back). Anything else is plain setup.
    static func fromInstallEnvironment(
        environment: [String: String] = CLIProcess.environment()
    ) -> SetupCeremonyKind {
        let raw = (environment["RV_FROM_INSTALL"] ?? "").lowercased()
        switch raw {
        case "1", "true", "yes":
            return .install
        case "upgrade":
            let from = environment["RV_INSTALL_FROM_VERSION"].flatMap { $0.isEmpty ? nil : $0 }
            return .upgrade(from: from)
        case "repair":
            return .repair
        case "rollback":
            return .rollback
        default:
            return .setup
        }
    }
}

enum InstallStart {
    /// `RV_INSTALL_STARTED_AT` (unix seconds, maybe fractional) when it is
    /// a time in the last hour; anything else is ignored.
    static func fromEnvironment(
        _ environment: [String: String] = CLIProcess.environment(), now: Date = Date()
    ) -> Date? {
        guard let raw = environment["RV_INSTALL_STARTED_AT"], let seconds = Double(raw), seconds.isFinite else {
            return nil
        }
        let started = Date(timeIntervalSince1970: seconds)
        let age = now.timeIntervalSince(started)
        guard age >= 0, age < 3600 else { return nil }
        return started
    }
}
