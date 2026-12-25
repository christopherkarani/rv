import Foundation
import RVIsolation
import RVPolicy
import RVPresentation
import RVService
import RVDomain
import RVSecrets

/// Which lifecycle operation an intent asks for. Selects the orchestration
/// path and the failure-output prefix (`setup` vs `uninstall`).
enum SetupIntentKind: String {
    case install
    case uninstall

    var failureCommand: SetupFailureCommand {
        switch self {
        case .install: .setup
        case .uninstall: .uninstall
        }
    }
}

/// Everything a command decides before handing control to the flow door.
/// Defaults mirror `SetupRun.setup`; commands pass what they parsed.
struct SetupIntent {
    var kind: SetupIntentKind
    var force: Bool = false
    var appearance: CLIAppearance = .robot
    var animate: Bool = false
    var ceremonyKind: SetupCeremonyKind = .setup
    /// Uninstall only: also delete the downloaded judge weights.
    var removeModels: Bool = false
    /// Uninstall only: also delete rv's data and the secret values it stored.
    var purge: Bool = false
    /// `rv setup --observe`: watch mode is gone; setup installs in the one
    /// posture and says so.
    var observe: Bool = false
    /// install.sh's start (`RV_INSTALL_STARTED_AT`): the verdict's time is
    /// the whole install's.
    var installStartedAt: Date? = nil
    /// Uninstall at a terminal: asks `Delete these too? [y/N]`; true deletes.
    var askDelete: (@Sendable () -> Bool)? = nil
    /// Uninstall at a terminal, never for an agent: the one-key reason.
    var askReason: (@Sendable () -> Int?)? = nil
    /// Uninstall: what the command printed above the steps.
    var uninstallOpened: UninstallOpened? = nil
    /// Uninstall: when the command started, for its last line's time.
    var startedAt: Date? = nil
    /// Explicit `--json` / `--robot`: stdout is one `rv.setup.v1` document.
    var json: Bool = false
}

/// The single deep entry into setup/uninstall. Owns environment construction;
/// commands build an intent and call `run`. The environment factory is
/// injectable so orchestration is provable without touching `$HOME`.
struct SetupFlow {
    var makeEnvironment: () -> SetupEnvironment?

    /// Production door; consults `SetupEnvironment.live`.
    static func live() -> SetupFlow {
        SetupFlow(makeEnvironment: { SetupEnvironment.live() })
    }

    func run(
        _ intent: SetupIntent,
        clock: any SetupCeremonyClock = ZeroSetupCeremonyClock(),
        write: (@Sendable (String) -> Void)? = nil
    ) -> SetupOutcome {
        guard let env = makeEnvironment() else {
            return SetupOutcome(
                stdout: "",
                stderr: CommandContext.homeMissingText(command: intent.kind.failureCommand.rawValue),
                exitCode: 1
            )
        }
        return run(intent, env: env, ownerAuthenticated: false, clock: clock, write: write)
    }

    /// The door for `rv setup`. `authenticate` is kept for callers; nothing
    /// setup does today sheds oversight, so it is never asked. The flow itself then runs on its own
    /// thread: it proves rvd answers before wiring hooks and that wait
    /// blocks (`ServiceReadiness.live`), so it must never park a
    /// cooperative-pool thread the readiness probe itself needs.
    func run(
        _ intent: SetupIntent,
        clock: any SetupCeremonyClock = ZeroSetupCeremonyClock(),
        write: (@Sendable (String) -> Void)? = nil,
        authenticate: () async throws -> Void
    ) async -> SetupOutcome {
        guard let env = makeEnvironment() else {
            return SetupOutcome(
                stdout: "",
                stderr: CommandContext.homeMissingText(command: intent.kind.failureCommand.rawValue),
                exitCode: 1
            )
        }
        return await runOffPool(intent, env: env, ownerAuthenticated: false, clock: clock, write: write)
    }

    private func runOffPool(
        _ intent: SetupIntent,
        env: SetupEnvironment,
        ownerAuthenticated: Bool,
        clock: any SetupCeremonyClock,
        write: (@Sendable (String) -> Void)?
    ) async -> SetupOutcome {
        nonisolated(unsafe) let flow = self
        nonisolated(unsafe) let env = env
        let clock = clock
        // A task-local does not cross into a Thread: carry the test seam over.
        let context = CLIProcess.context
        return await withCheckedContinuation { continuation in
            Thread {
                let outcome = CLIProcess.$context.withValue(context) {
                    flow.run(intent, env: env, ownerAuthenticated: ownerAuthenticated, clock: clock, write: write)
                }
                continuation.resume(returning: outcome)
            }.start()
        }
    }

    private func run(
        _ intent: SetupIntent,
        env: SetupEnvironment,
        ownerAuthenticated: Bool,
        clock: any SetupCeremonyClock,
        write: (@Sendable (String) -> Void)?
    ) -> SetupOutcome {
        switch intent.kind {
        case .install:
            return SetupRun.setup(
                env,
                appearance: intent.appearance,
                ceremonyKind: intent.ceremonyKind,
                force: intent.force,
                guardRequest: intent.observe ? .observe : .keep,
                clock: clock,
                animate: intent.animate,
                write: write,
                json: intent.json,
                startedAt: intent.installStartedAt
            )
        case .uninstall:
            return SetupRun.uninstall(
                env,
                removeModels: intent.removeModels,
                purge: intent.purge,
                appearance: intent.appearance,
                clock: clock,
                animate: intent.animate,
                write: write,
                askDelete: intent.askDelete,
                askReason: intent.askReason,
                opened: intent.uninstallOpened,
                startedAt: intent.startedAt
            )
        }
    }
}

extension SetupEnvironment {
    /// Production construction, consulted by the flow door by default.
    static func live(
        environment: [String: String] = CLIProcess.environment()
    ) -> SetupEnvironment? {
        guard let home = HomeDirectory(validating: environment["HOME"] ?? "") else { return nil }
        let pathEntries = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let executable = Bundle.main.executableURL
        let loginHome = LoginHome.matchesProcessHome(home.rawValue)
        let fileManager = FileManager.default
#if os(Linux)
        let supervisor = EvaluateSupervisor.systemdUser
        let touchLaunchd = false
        let touchSystemd = loginHome
#else
        let supervisor = EvaluateSupervisor.launchd
        let touchLaunchd = loginHome
        let touchSystemd = false
#endif
        var setup = SetupEnvironment(
            home: home,
            pathEntries: pathEntries,
            rvPath: resolveRv(home: home.rawValue),
            rvdPath: resolveRvd(home: home.rawValue),
            fileManager: fileManager,
            launchctl: ProcessLaunchctl(),
            systemctl: ProcessSystemctl(),
            touchLaunchd: touchLaunchd,
            touchSystemd: touchSystemd,
            supervisor: supervisor,
            installAnalytics: BlockingInstallAnalytics.live(home: home, environment: environment),
            runningExecutable: executable?.path
        )
        setup.daemonTrust = DaemonTrustProbe.live
        setup.serviceAnswers = ServiceReadiness.live(home: home)
        setup.serviceAnswersNow = ServiceReadiness.liveOnce(home: home)
        setup.currentRvdAnswers = ServiceReadiness.liveCurrent(home: home, rvdPath: setup.rvdPath)
        let captured = environment
        setup.found = { SetupFound.live(home: home, environment: captured) }
        setup.parked = { UninstallParked.live(home: home) }
        setup.rvdStillRunning = SetupRun.rvdStillRunning
        setup.leaveAnalytics = SetupRun.liveLeaveAnalytics
        if setup.managesService {
            setup.proof = SetupProof.live(home: home)
            setup.watchesAgents = true
        }
        setup.shellEnvironment = environment.filter { $0.key == "ZDOTDIR" || $0.key == "XDG_CONFIG_HOME" }
        let rvdLog = RVDLogFile.path(home: home.rawValue)
        setup.rvdLogTail = { RvdLogTail.last(path: rvdLog) }
#if os(Linux)
        setup.directRvd = ProcessDirectRvd()
        // The directly started rvd inherits this environment.
        let xdgRuntimeDir = environment["XDG_RUNTIME_DIR"]
        setup.uncreatableRuntimeDirectory = {
            UnixSocketPath.uncreatableUserRuntimeDirectory(xdgRuntimeDir: xdgRuntimeDir, uid: getuid())
        }
        if loginHome {
            let owner = "\(UnixSocketPath.userRuntimeRoot)/\(setup.uid())/\(UnixSocketPath.directoryName)"
            let inherited = UnixSocketPath.clientSocket(xdgRuntimeDir: xdgRuntimeDir, uid: setup.uid())?
                .url.deletingLastPathComponent().path
            setup.runtimeSocketDirectories = [owner] + (inherited.map { $0 == owner ? [] : [$0] } ?? [])
        }
        setup.custodianSystemPaths = [
            MCPCustodianSetup.keyUnit, MCPCustodianSetup.presenceUnit, MCPCustodianSetup.pamFile,
            MCPCustodianSetup.directory, MCPCustodianSetup.state,
        ]
#endif
        setup.secretKeychain = .live
#if os(macOS)
        setup.mcpOAuthItems = .keychain
#else
        setup.mcpOAuthItems = .keyring
        setup.mcpOAuthItemsReachable = {
            if case .available = SecretServiceTool.availability() { true } else { false }
        }
#endif
        setup.resolveInterpreter = { AdapterRuntime.chooseRunnable($0, pathEntries: pathEntries) }
        setup.judgeBundleInstalled = { JudgeRuntime.selectsBundle(home: $0) }
        setup.keeperService = SetupRun.liveKeeperService
        let agents = AgentHookUse.live(home: home, environment: environment)
        setup.hookUse = agents.uses
        let plugin = AgentPlugin(
            environment: environment, layout: OwnedPaths(home: home), files: FileOps(fileManager: fileManager))
        setup.turnOnPlugins = plugin.turnOn
        setup.forgetPlugins = plugin.forget
        let counted = setup
        setup.takeBackCount = { TakeBackPlan.make(.live(env: counted, includeBoxes: false)).count }
        return setup
    }
}
