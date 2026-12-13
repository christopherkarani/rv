#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVService
import RVDomain

extension SetupRun {
    /// Renders the plist and, when this HOME owns the real launchd session,
    /// (re)loads it. Returns the domain the job landed in, if it was loaded.
    @discardableResult
    static func writeLaunchAgent(
        env: SetupEnvironment,
        layout: OwnedPaths,
        files: FileOps
    ) throws(SetupError) -> String? {
        let body = try LaunchAgentTemplate.rendered(rvdPath: env.rvdPath)
        do {
            try files.write(body, to: layout.launchAgent)
        } catch {
            throw SetupError.launchAgentWriteFailed
        }
        let domain: String? =
            env.touchLaunchd
            ? try loadLaunchAgent(
                env: env, plist: URL(fileURLWithPath: layout.launchAgent), label: launchAgentLabel)
            : nil
        return domain
    }

    // Wired by setup alone, never by `writeLaunchAgent`: restart reloads
    // rvd only, and booting out the custodian would
    // kill an approval waiting on Touch ID.
    // The approvals custodian ships separately (RVApprovals.app). Register it
    // only when the bundle executable is installed; without it MCP approvals
    // stay disabled and every other setup step is unaffected.
    static func writeCustodianLaunchAgent(
        env: SetupEnvironment,
        layout: OwnedPaths,
        files: FileOps
    ) throws(SetupError) {
        guard env.fileManager.isExecutableFile(atPath: layout.custodianAppExecutable) else { return }
        let body = try LaunchAgentTemplate.renderedCustodian(
            custodianPath: layout.custodianAppExecutable)
        do {
            try files.write(body, to: layout.custodianLaunchAgent)
        } catch {
            throw SetupError.launchAgentWriteFailed
        }
        if env.touchLaunchd {
            try loadLaunchAgent(
                env: env,
                plist: URL(fileURLWithPath: layout.custodianLaunchAgent),
                label: custodianLaunchAgentLabel)
        }
    }

    /// The judge pool supervisor, `rv-judge` beside rvd (rvd pins it there).
    static func judgeExecutable(rvdPath: String) -> String {
        (rvdPath as NSString).deletingLastPathComponent + "/rv-judge"
    }

    /// Registers `dev.rv.judge` when `rv-judge` is installed beside rvd,
    /// before rvd, so rvd's first judged call finds the pool. Never fatal:
    /// without the pool rvd's judged calls go to review, so a problem is
    /// returned for setup to warn about (and doctor reports), and every
    /// other setup step goes ahead.
    static func writeJudgeLaunchAgent(
        env: SetupEnvironment,
        layout: OwnedPaths,
        files: FileOps
    ) -> JudgeAgentProblem? {
        let judge = judgeExecutable(rvdPath: env.rvdPath)
        guard env.fileManager.isExecutableFile(atPath: judge) else { return .missing(judge) }
        do {
            let body = try LaunchAgentTemplate.renderedJudge(judgePath: judge)
            try files.write(body, to: layout.judgeLaunchAgent)
            if env.touchLaunchd {
                try loadLaunchAgent(
                    env: env,
                    plist: URL(fileURLWithPath: layout.judgeLaunchAgent),
                    label: judgeLaunchAgentLabel)
            }
        } catch {
            return .notLoaded
        }
        return nil
    }

    /// An operator start (setup, `rv service restart|start`) is not a crash
    /// loop: forget rvd's early exits so the new rvd starts without waiting
    /// out `StartupBackoff`.
    static func clearStartupBackoff(_ env: SetupEnvironment) {
        StartupBackoffStore.live(home: env.home.rawValue).reset()
        // The next rvd start then reads as an owner restart, not a crash.
        RVDHealthLog.live(home: env.home.rawValue).append(RVDHealthEvent(event: .ownerRestart))
    }

    /// Polling cadence and ceiling for the job to leave launchd after bootout.
    static let unloadPollInterval: TimeInterval = 0.1
    static let unloadPollLimit: TimeInterval = 3.0
    /// `gui/` bootstrap attempts and the backoff before each retry. launchctl
    /// commonly answers 5 (Input/output error) right after a bootout.
    static let bootstrapBackoff: [TimeInterval] = [0.25, 0.5]

    /// Boots out both domains, waits for the job to leave, then bootstraps
    /// into `gui/<uid>` (where Aqua hosts resolve the Mach service), retrying
    /// briefly. `user/<uid>` is used only when no `gui/` domain exists (SSH /
    /// Background session); a job there is unreachable from Aqua hosts, so a
    /// failing `gui/` bootstrap is an error, never a silent `user/` landing.
    @discardableResult
    static func loadLaunchAgent(
        env: SetupEnvironment, plist: URL, label: String = launchAgentLabel
    ) throws(SetupError) -> String {
        let uid = env.uid()
        if label == launchAgentLabel {
            announceRvdRestart(env)
        }
        for domain in LaunchdDomain.bootoutOrder(uid: uid) {
            try? env.launchctl.bootout(domain: domain, label: label)
        }
        waitUntilUnloaded(env: env, uid: uid, label: label)

        let gui = LaunchdDomain.gui(uid)
        guard env.launchctl.domainExists(gui) else {
            let user = LaunchdDomain.user(uid)
            if acceptBootstrap(env.launchctl, domain: user, plist: plist, label: label) {
                return user
            }
            throw SetupError.launchctlApplyFailed(.bootstrap)
        }
        if acceptBootstrap(env.launchctl, domain: gui, plist: plist, label: label) {
            return gui
        }
        for delay in bootstrapBackoff {
            env.sleep(delay)
            if acceptBootstrap(env.launchctl, domain: gui, plist: plist, label: label) {
                return gui
            }
        }
        throw SetupError.launchctlApplyFailed(.bootstrap)
    }

    private static func waitUntilUnloaded(env: SetupEnvironment, uid: uid_t, label: String) {
        let domains = LaunchdDomain.bootoutOrder(uid: uid)
        let maxPolls = Int((unloadPollLimit / unloadPollInterval).rounded(.down))
        var polls = 0
        while polls < maxPolls,
            domains.contains(where: { env.launchctl.isLoaded(domain: $0, label: label) })
        {
            env.sleep(unloadPollInterval)
            polls += 1
        }
    }

    static func acceptBootstrap(
        _ launchctl: any LaunchctlApplying,
        domain: String,
        plist: URL,
        label: String = launchAgentLabel
    ) -> Bool {
        do {
            try launchctl.bootstrap(domain: domain, plist: plist)
            return true
        } catch {
            return launchctl.isLoaded(domain: domain, label: label)
        }
    }

    /// How setup got rvd running on Linux.
    enum LinuxServiceStart: Equatable {
        /// HOME is not the login home: the unit is written, nothing started.
        case notTouched
        /// `systemctl --user enable --now`.
        case systemd
        /// No systemd user manager: rvd runs unsupervised (`DirectRvd`).
        case direct
    }

    /// Writes the unit, then starts it through the user manager, or, when
    /// none answers, runs rvd directly so hooks work now. The unit stays
    /// written either way, for a later login that has systemd.
    @discardableResult
    static func writeSystemdUserUnit(
        env: SetupEnvironment,
        layout: OwnedPaths,
        files: FileOps
    ) throws(SetupError) -> LinuxServiceStart {
        let body = try SystemdUserTemplate.rendered(rvdPath: env.rvdPath)
        do {
            try files.write(body, to: layout.systemdUserUnit)
        } catch {
            throw SetupError.systemdUnitWriteFailed
        }
        guard env.touchSystemd else { return .notTouched }
        guard env.systemctl.userManagerReachable() else {
            try startDirectRvd(env: env, onlyIfStopped: true)
            return .direct
        }
        do {
            try env.systemctl.enableNow(unit: SystemdUserTemplate.unitName)
        } catch {
            throw SetupError.systemdApplyFailed(.enable)
        }
        return .systemd
    }

    /// Starts rvd without a supervisor. A trusted rvd that already answers
    /// is kept when `onlyIfStopped` (it may be the user's own supervisor's);
    /// otherwise this user's copies of the installed rvd, including one an
    /// upgrade replaced, are stopped first so two never fight over the
    /// socket.
    static func startDirectRvd(env: SetupEnvironment, onlyIfStopped: Bool) throws(SetupError) {
        guard env.fileManager.isExecutableFile(atPath: env.rvdPath) else {
            throw SetupError.rvdMissing(env.rvdPath)
        }
        if onlyIfStopped, env.serviceAnswersNow() { return }
        // rvd would exit at once and only its log would say why.
        if let directory = env.uncreatableRuntimeDirectory() {
            throw SetupError.userRuntimeDirectoryMissing(directory: directory, uid: env.uid())
        }
        announceRvdRestart(env)
        env.directRvd.stop(rvdPath: env.rvdPath)
        do {
            try env.directRvd.start(rvdPath: env.rvdPath)
        } catch {
            throw SetupError.directStartFailed(rvdPath: env.rvdPath)
        }
    }

    /// About to stop rvd on purpose (bootout + bootstrap, kickstart, a
    /// restart): write `restarting` to the rvd state marker so observe-mode
    /// hooks keep stepping aside until the new rvd re-arms it. Only callers
    /// that touch the real supervisor (HOME is the login home) reach here.
    static func announceRvdRestart(_ env: SetupEnvironment) {
        RVDStateMarker.writeRestarting(path: OwnedPaths(home: env.home).rvdStateMarker)
    }

    static func evaluateServicePath(layout: OwnedPaths, supervisor: EvaluateSupervisor) -> String {
        switch supervisor {
        case .launchd:
            layout.launchAgent
        case .systemdUser:
            layout.systemdUserUnit
        }
    }
}
