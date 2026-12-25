#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVAnalytics
import RVDomain
import RVHooks
import RVIsolation
import RVPolicy
import RVPresentation
import RVSecrets
import RVService

struct SetupOutcome: Equatable, Sendable {
    var stdout: String
    var stderr: String
    var exitCode: Int32
    /// Pretty ceremony already wrote to the live sink; caller must not reprint `stdout`.
    var emitted: Bool

    init(stdout: String, stderr: String = "", exitCode: Int32, emitted: Bool = false) {
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
        self.emitted = emitted
    }

    static let ok = SetupOutcome(stdout: "", exitCode: 0)
}

extension HookHost {
    func adapterResource() throws -> HostAdapterResource {
        try HostAdapterResources.load(for: self)
    }
}

struct SetupEnvironment {
    var home: HomeDirectory
    var pathEntries: [String]
    var rvPath: String
    var rvdPath: String
    var fileManager: FileManager
    var launchctl: any LaunchctlApplying
    var systemctl: any SystemctlApplying
    var touchLaunchd: Bool
    var touchSystemd: Bool
    var supervisor: EvaluateSupervisor
    var installAnalytics: any InstallAnalyticsCapturing
    /// Injected so launchd domains are provable without the real uid.
    var uid: () -> uid_t = { getuid() }
    /// Injected so launchctl polling and retry backoff run instantly in tests.
    var sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    /// The `rv-cli` binary running this setup (nil when unknown). Setup that
    /// touches the real supervisor must run from the installed bin dir.
    var runningExecutable: String? = nil
    /// True while an organization gate pins enforce. Injected so the
    /// managed-gate paths of `rv setup` / `rv host mode` are provable
    /// without a root-owned bundle.
    var managedEnforce: (HomeDirectory) -> Bool = { ManagedGate.pinsEnforce(home: $0) }
    /// Would hooks trust the `rvd` at a path? Nil skips the check (tests,
    /// Linux). Live: `DaemonTrustProbe.live`.
    var daemonTrust: (String) -> DoctorServiceTrust? = { _ in nil }
    /// Bounded wait for rvd to answer a health round-trip once the service
    /// is started. Setup wires no hook until it returns true. Blocking.
    /// Default true for isolated test HOMEs; live: `ServiceReadiness.live`.
    var serviceAnswers: () -> Bool = { true }
    /// After an upgrade: the bounded wait, where only an answer from the
    /// rvd now installed counts (`RvdIdentity`). Default true; live:
    /// `ServiceReadiness.liveCurrent`.
    var currentRvdAnswers: () -> Bool = { true }
    /// Setup's test stop (`SetupProof`): asks rvd about `rm -rf ~`, never
    /// runs it. Nil skips the step (no rvd this run manages, tests).
    var proof: (() -> SetupProofOutcome)? = nil
    /// Keys and MCP servers a fresh install found (`SetupFound`), said as
    /// lines with their commands, never asked. Default none (tests).
    var found: () -> SetupFound = { .none }
    /// How many things rv put on this Mac (`TakeBackPlan`), for the
    /// promise a fresh install ends with. Default nil: no line (tests).
    var takeBackCount: () -> Int? = { nil }
    /// Boxes that never ended and folders rv set aside for them, which
    /// uninstall brings home first (`UninstallParked.live`). Default none
    /// (tests): a test must never see or move the owner's real folders.
    var parked: () -> [UninstallParked] = { [] }
    /// Uninstall's second look: an rvd process still running after rv let
    /// go of it (it gets two seconds). Default false (tests): a test must
    /// never read the owner's real rvd.
    var rvdStillRunning: () -> Bool = { false }
    /// Where uninstall's one-key reason goes, read before anything is
    /// removed. Default nowhere (tests); live: `SetupRun.liveLeaveAnalytics`.
    var leaveAnalytics: (HomeDirectory) -> AnalyticsCoordinator? = { _ in nil }
    /// `ZDOTDIR` and `XDG_CONFIG_HOME`, where install.sh put its PATH line
    /// (`InstallerPathLine`). Default none: `~/.zshrc`, `~/.config`.
    var shellEnvironment: [String: String] = [:]
    /// Setup installs the agent watch (`AgentWatch`). Default false
    /// (tests); live: true.
    var watchesAgents = false
    /// The last line of rvd's log, shown when rvd did not answer.
    var rvdLogTail: () -> String? = { nil }
    /// One immediate health round-trip, no wait: does a trusted rvd answer
    /// right now? Default false; live: `ServiceReadiness.liveOnce`.
    var serviceAnswersNow: () -> Bool = { false }
    /// Starts and stops an unsupervised rvd when Linux has no systemd user
    /// manager. Default touches no process; live: `ProcessDirectRvd`.
    var directRvd: any DirectRvdLaunching = SilentDirectRvd()
    /// Linux, no systemd user manager: the runtime directory a directly
    /// started rvd would bind under (`/run/user/<uid>`, XDG_RUNTIME_DIR
    /// unset) when it is missing and only root can create it. Nil when rvd
    /// can use or create it. Default nil; live:
    /// `UnixSocketPath.uncreatableUserRuntimeDirectory`.
    var uncreatableRuntimeDirectory: () -> String? = { nil }
    /// The absolute path of a runnable interpreter (`python3`), baked into
    /// the hook command; nil when none runs. Setup will not wire a host
    /// whose hook command needs one that does not. Default
    /// `/usr/bin/<name>` for tests; live: `AdapterRuntime.chooseRunnable`
    /// (a protected system interpreter's real path, else this PATH).
    var resolveInterpreter: (String) -> String? = { "/usr/bin/" + $0 }
    /// `rv uninstall --purge` deletes the values rv stored under
    /// `SecretKeychain.service` through this. Default deletes nothing and
    /// reports every delete as failed; live: `SecretKeychainWriter.live`.
    var secretKeychain = SecretKeychainWriter(store: { _, _, _ in false }, delete: { _, _ in false })
    /// Linux: rvd's runtime socket directories: `/run/user/<uid>/rv`
    /// (systemd's rvd) and `$XDG_RUNTIME_DIR/rv` when this environment sets
    /// another one (a directly started rvd inherits it). Empty on macOS (the
    /// socket sits in the config dir), for a HOME that is not the login
    /// home, and in tests.
    var runtimeSocketDirectories: [String] = []
    /// The system key store `rv mcp connect` keeps OAuth tokens in
    /// (`MCPOAuthTokenStore.keychainService`, account = server name), so
    /// uninstall names them and `--purge` deletes them through
    /// `secretKeychain`. Default nil: they are files in the config dir.
    var mcpOAuthItems: MCPOAuthItems?
    /// Whether that key store can be asked at all. `secretKeychain` takes a
    /// missing `secret-tool` for "rv never stored anything", and for an
    /// OAuth item rv knows that it did. Live: true on macOS.
    var mcpOAuthItemsReachable: () -> Bool = { true }
    /// System files `sudo rv mcp custodian install` writes. Uninstall only
    /// names the ones present. Default none; live Linux: the custodian's.
    var custodianSystemPaths: [String] = []
    /// Does a valid judge bundle sit where rvd looks? Setup warns only then
    /// about a missing or unloaded judge pool agent. Default false (tests);
    /// live: `JudgeRuntime.bundleHealth`.
    var judgeBundleInstalled: (HomeDirectory) -> Bool = { _ in false }
    /// Loads (true) or stops (false) rv's keeper (`dev.rv.keeper`) with the
    /// real supervisor. Default does nothing (tests); live:
    /// `SetupRun.liveKeeperService`.
    var keeperService: (SetupEnvironment, Bool) -> Void = { _, _ in }

    /// Asks agents whether they run rv's hook. Default asks nobody (tests);
    /// live: `AgentHookUse`.
    var hookUse: ([HookHost]) -> [HookHost: HookUse] = { _ in [:] }
    /// Turns rv's plugin on in agents that keep a new one off, and takes it
    /// out of an agent's settings again. Default does nothing (tests); live:
    /// `AgentPlugin`.
    var turnOnPlugins: ([HookHost]) -> Void = { _ in }
    var forgetPlugins: ([HookHost]) -> Void = { _ in }

    /// This run loads the real launchd/systemd service, so it can (and
    /// must) prove rvd answers before wiring hooks.
    var managesService: Bool { touchLaunchd || touchSystemd }

    /// Curl install copies `rv` (C hook), `rv-cli`, and `rvd`.
    /// Adapters bake `$HOME/.local/bin/rv`, not `rv-cli`. Do not walk PATH.
    static func resolveRv(home: String) -> String {
        home + "/.local/bin/rv"
    }

    /// The hook client `rv` only trusts the `rvd` beside it, so the service
    /// must run that exact binary: `$HOME/.local/bin/rvd`, never the `rvd`
    /// beside whichever `rv-cli` happens to run setup (e.g. `.build/`).
    static func resolveRvd(home: String) -> String {
        (resolveRv(home: home) as NSString).deletingLastPathComponent + "/rvd"
    }
}
