#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVAnalytics
import RVDomain
import RVHistory
import RVHooks
import RVPolicy
import RVPresentation
import RVService

/// What setup does with the machine-wide `guard.mode`.
enum SetupGuardRequest: Equatable {
    /// Plain `rv setup`: `guard.mode` is never touched.
    case keep
    /// `rv setup --observe`. `ownerAuthenticated` records whether the owner
    /// was checked; it must be true when `observeShedsOversight` holds.
    case observe(ownerAuthenticated: Bool)
}

enum SetupRun {
    static let launchAgentLabel = "dev.rv.evaluate"
    static let custodianLaunchAgentLabel = "dev.rv.mcp-custodian"
    static let judgeLaunchAgentLabel = "dev.rv.judge"
    /// One-line repair when installed binaries (rvd, pack bundle) are missing.
    static let reinstallHint = "reinstall rv (curl -fsSL https://rykanv.com/install | sh)"

    static func setup(
        _ env: SetupEnvironment,
        appearance: CLIAppearance = .robot,
        ceremonyKind: SetupCeremonyKind = .setup,
        force: Bool = false,
        guardRequest: SetupGuardRequest = .keep,
        clock: any SetupCeremonyClock = ZeroSetupCeremonyClock(),
        animate: Bool = false,
        write: (@Sendable (String) -> Void)? = nil,
        json: Bool = false,
        startedAt: Date? = nil
    ) -> SetupOutcome {
        if ceremonyKind == .rollback {
            return quietSetup(env, force: force, guardRequest: guardRequest)
        }
        if json == false, case .pretty(let palette) = appearance {
            return prettySetup(
                env, palette: palette, kind: ceremonyKind, force: force, guardRequest: guardRequest,
                animate: animate, write: write, startedAt: startedAt)
        }
        do {
            var quiet = QuietSetupPhases()
            let report = try perform(env, force: force, guardRequest: guardRequest, phases: &quiet).report
            GuardedAgents.write(
                Set(HookHost.setupSlotOrder.filter { report.slots.kind(for: $0) == .wired }),
                layout: OwnedPaths(home: env.home), files: FileOps(fileManager: env.fileManager))
            let formatted = SetupFormat.stdout(
                report: report,
                appearance: appearance,
                ceremonyKind: ceremonyKind,
                clock: clock,
                animate: animate,
                write: write
            )
            let refusals = report.unwiredForMissingInterpreter.keys.sorted().map { interpreter in
                AdapterRuntime.setupRefusal(
                    hosts: report.unwiredForMissingInterpreter[interpreter] ?? [], interpreter: interpreter)
            }
            let observing = GuardConfig.read(home: env.home).machineMode == .observe
            let direct = report.serviceStartedDirectly
                ? DirectRvd.notice(command: "setup", rvPath: env.rvPath, rvdPath: env.rvdPath, observing: observing)
                : ""
            return SetupOutcome(
                stdout: json ? robotDocument(report, env: env) : formatted.text,
                stderr: observeNotice(guardRequest, env: env)
                    + serviceWarning(report, observing: observing)
                    + direct
                    + agentSkillWarning(report)
                    + judgeWarning(report, env: env)
                    + refusals.joined(),
                exitCode: refusals.isEmpty ? 0 : EX_UNAVAILABLE,
                emitted: json ? false : formatted.emitted
            )
        } catch {
            let output = setupFailureOutput(error, command: .setup)
            return failureOutcome(stderr: output.stderr, exitCode: setupExitCode(error, output.exitCode), json: json)
        }
    }

    /// 75 when rvd never answered (install.sh rolls an upgrade back on it),
    /// otherwise the failure's own code. Setup only: `rv service restart`
    /// keeps its 69.
    static func setupExitCode(_ error: SetupError, _ code: Int32) -> Int32 {
        error.rvdDidNotAnswer ? EX_TEMPFAIL : code
    }

    /// `rv.setup.v1` for `rv setup --json`, newline-terminated.
    static func robotDocument(_ report: SetupReport, env: SetupEnvironment) -> String {
        let slots = report.slots
        let outcome: String
        switch slots.closer {
        case .quiet: outcome = "unchanged"
        case .hostless: outcome = "no_hosts"
        case .complete: outcome = "complete"
        case .skipped: outcome = "skipped"
        }
        let service: String
        if report.serviceSkippedMissingRvd != nil {
            service = "rvd_missing"
        } else if env.managesService == false {
            service = "not_managed"
        } else if report.serviceStartedDirectly {
            service = "direct"
        } else {
            service = env.supervisor == .launchd ? "launchd" : "systemd"
        }
        let missing = report.unwiredForMissingInterpreter.mapValues { $0.map(\.rawValue) }
        let payload = SetupRobotPayload(
            ok: missing.isEmpty,
            outcome: outcome,
            hosts: Dictionary(uniqueKeysWithValues: slots.detected.map { host in
                (host.rawValue, slots.kind(for: host) == .occupied ? "occupied" : "wired")
            }),
            wrote: slots.wrote.map(\.rawValue).sorted(),
            service: service,
            unwiredMissingInterpreter: missing.isEmpty ? nil : missing,
            judgeAgent: judgeAgentProblem(report, env: env).map {
                switch $0 {
                case .missing: "rv_judge_missing"
                case .notLoaded: "not_loaded"
                }
            },
            error: nil
        )
        return robotJSON(payload)
    }

    private static func robotJSON(_ payload: SetupRobotPayload) -> String {
        // Plain Codable payload: encoding cannot fail (see RobotDocument).
        ((try? RobotDocument.setup(payload).render()) ?? "{}") + "\n"
    }

    /// A failed setup: stderr carries the failure; under `--json` stdout
    /// also carries it as an `ok: false` document.
    static func failureOutcome(stderr: String, exitCode: Int32, json: Bool) -> SetupOutcome {
        SetupOutcome(
            stdout: json ? robotJSON(.failure(stderr)) : "",
            stderr: stderr,
            exitCode: exitCode
        )
    }

    /// Names each agent skill setup kept or could not write. The hook
    /// works without it; the agent just does not get rv's instructions.
    static func agentSkillWarning(_ report: SetupReport) -> String {
        report.agentSkillNotes.map { note in
            switch note {
            case .kept(let path):
                return """
                    rv setup: kept \(path): it is not rv's copy (changed outside rv, a link, or not a plain file)
                    fix: the hook is wired either way; to install rv's agent skill, move that file or link aside, then run rv setup again

                    """
            case .writeFailed(let path, let reason):
                return """
                    rv setup: could not write \(path): \(reason)
                    fix: the hook is wired either way; to install rv's agent skill, make every folder on that path a folder you own, then run rv setup again

                    """
            }
        }.joined()
    }

    /// The judge agent's problem, only when a bundle makes it matter.
    static func judgeAgentProblem(_ report: SetupReport, env: SetupEnvironment) -> JudgeAgentProblem? {
        guard let problem = report.judgeAgent, env.judgeBundleInstalled(env.home) else { return nil }
        return problem
    }

    /// With a judge bundle installed, a judge pool that is not running sends
    /// every judged call to review; say so. Silent without a bundle: then
    /// nothing is judged.
    static func judgeWarning(_ report: SetupReport, env: SetupEnvironment) -> String {
        guard let problem = judgeAgentProblem(report, env: env) else { return "" }
        switch problem {
        case .missing(let path):
            return """
                rv setup: a judge bundle is installed but rv-judge is missing at \(path); judged calls will go to review
                fix: \(reinstallHint)

                """
        case .notLoaded:
            return """
                rv setup: \(judgeLaunchAgentLabel) could not be registered with launchd; judged calls will go to review
                fix: run rv setup again; rv doctor shows the judge pool's state

                """
        }
    }

    /// Hooks wired with no service behind them deny every tool call (under
    /// observe they let every call run unchecked); say so.
    static func serviceWarning(_ report: SetupReport, observing: Bool) -> String {
        guard let missing = report.serviceSkippedMissingRvd else { return "" }
        let effect = observing ? "hooks will let tool calls run unchecked" : "hooks will deny tool calls"
        return """
            rv setup: rvd not found at \(missing); the service was not installed, so \(effect)
            fix: \(reinstallHint)

            """
    }

    /// Confirms observe mode and names hosts whose stored `block` entry
    /// still outranks it.
    private static let observeNoticeLine =
        "rv setup: observe mode on: rv logs what it would block instead of blocking (rv blocks lists them)"

    static func observeNotice(_ request: SetupGuardRequest, env: SetupEnvironment) -> String {
        guard case .observe = request else { return "" }
        // An unreadable config pins no host: rvd reads it as enforce.
        guard case .entries(let stored) = hostModeStore(env).read() else {
            return Self.observeNoticeLine + "\n"
        }
        let pinned = stored
            .filter { $0.value == .block }
            .keys.map(\.rawValue).sorted()
        var line = Self.observeNoticeLine
        for host in pinned {
            line += "; \(host) stays block (\(CommandVocabulary.Alias.watch.invocation) \(host) to change)"
        }
        return line + "\n"
    }

    /// True when `--observe` would shed oversight: the configured
    /// machine-wide mode (never `RV_GUARD_MODE`) is enforce and some host
    /// is wired or broken (a broken hook can still fire). A fresh install
    /// only adds oversight. Throws
    /// `observePinnedByOrganization` under an organization gate.
    static func observeShedsOversight(_ env: SetupEnvironment) throws(SetupError) -> Bool {
        if env.managedEnforce(env.home) { throw .observePinnedByOrganization }
        guard GuardConfig.read(home: env.home).machineMode == .enforce else { return false }
        let installations = try inspectInstallations(layout: OwnedPaths(home: env.home), env: env)
        return HookHost.allCases.contains { [.wired, .broken].contains(installations.state(for: $0)) }
    }

    /// Stores `guard.mode: observe` before any hook is attached, after the
    /// owner check when the change sheds oversight.
    private static func applyGuardRequest(_ request: SetupGuardRequest, env: SetupEnvironment) throws(SetupError) {
        guard case .observe(let ownerAuthenticated) = request else { return }
        if try observeShedsOversight(env), ownerAuthenticated == false {
            throw .ownerAuthenticationRequired
        }
        do {
            try ConfigChangeAudit.$authorization.withValue(ownerAuthenticated ? "owner (loosening check)" : nil) {
                try hostModeStore(env).saveGlobalObserve()
            }
        } catch let unrecorded as ConfigChangeUnrecorded {
            throw .guardModeUnrecorded(unrecorded)
        } catch OwnerConfigWriteError.unreadable {
            throw .guardConfigUnreadable
        } catch {
            throw .guardModeWriteFailed
        }
    }

    private static func hostModeStore(_ env: SetupEnvironment) -> HostModeStore {
        HostModeStore(configDirectory: RVPolicyPaths.configDirectory(home: env.home))
    }

    /// Setup that loads the real supervisor must run from the hook's bin dir:
    /// the plist names `rvd` there, and a different build's `rv-cli` would
    /// wire hooks for binaries that were never installed.
    static func requireInstalledCopy(_ env: SetupEnvironment) throws(SetupError) {
        guard env.touchLaunchd || env.touchSystemd, let running = env.runningExecutable else { return }
        let runningDirectory = canonicalDirectory(of: running)
        let installedDirectory = canonicalDirectory(of: env.rvPath)
        guard runningDirectory != installedDirectory else { return }
        throw SetupError.notInstalledCopy(running: running, installedRv: env.rvPath)
    }

    private static func canonicalDirectory(of path: String) -> String {
        URL(fileURLWithPath: path).deletingLastPathComponent().resolvingSymlinksInPath().path
    }

    private static func failureOutcome(
        _ error: SetupError,
        command: SetupFailureCommand
    ) -> SetupOutcome {
        let output = setupFailureOutput(error, command: command)
        return SetupOutcome(stdout: "", stderr: output.stderr, exitCode: output.exitCode)
    }

    /// Hooks fail closed on an rvd they cannot trust, so wiring them to one
    /// denies every tool call. Refuse before writing anything; `--force`
    /// replaces occupied hooks and cannot make the daemon trusted.
    static func requireTrustedDaemon(_ env: SetupEnvironment) throws(SetupError) {
        guard env.fileManager.isExecutableFile(atPath: env.rvdPath),
            let trust = env.daemonTrust(env.rvdPath),
            trust.satisfied == false
        else { return }
        throw SetupError.daemonUntrusted(
            reason: trust.reason ?? "untrusted", fix: DaemonTrustProbe.fix(trust)
        )
    }

    static func perform<Phases: SetupPhases>(
        _ env: SetupEnvironment,
        force: Bool,
        guardRequest: SetupGuardRequest,
        startsService: Bool = true,
        phases: inout Phases
    ) throws(SetupError) -> SetupPerformed {
        var env = env
        try requireInstalledCopy(env)
        try requireTrustedDaemon(env)
        try applyGuardRequest(guardRequest, env: env)
        let files = FileOps(fileManager: env.fileManager)
        let layout = OwnedPaths(home: env.home)
        // An agent rv wired before and no longer finds gets its hook back.
        let installations = try inspectInstallations(layout: layout, env: env).rewiring(
            remembered: WiredAgentsRecord(
                configDirectory: URL(fileURLWithPath: layout.configDirectory, isDirectory: true)).read(),
            exists: { files.fileExists($0) || files.isSymbolicLink($0) })
        // An organization gate keeps every detected host wired: `off` would
        // drop the hook and with it the org policy.
        // An unreadable config stores no `off`: every detected host is wired.
        let stored = HostModeStore(
            configDirectory: URL(fileURLWithPath: layout.configDirectory, isDirectory: true)
        ).read()
        var offHosts: Set<HookHost> = []
        if !env.managedEnforce(env.home), case .entries(let entries) = stored {
            offHosts = Set(entries.filter { $0.value == .off }.keys)
        }
        let plan = SetupWorkPlanBuilder.make(
            installations: installations,
            layout: layout,
            force: force,
            rvdIsExecutable: env.fileManager.isExecutableFile(atPath: env.rvdPath),
            offHosts: offHosts,
            missingInterpreters: pinInterpreters(
                installations: installations, offHosts: offHosts, force: force, env: &env)
        )
        var steps = plan
        if startsService == false {
            // The agent watch's run: rvd is already answering; never restart it.
            steps.steps.removeAll { [.createConfigDirectory, .writeLaunchAgent, .skipLaunchAgent].contains($0) }
        }
        let report = try HostLifecycle.attach(steps, env: env, layout: layout, files: files, phases: &phases)
        if startsService, env.managesService {
            AgentWatch.install(env: env, layout: layout, files: files)
        }
        return SetupPerformed(report: report, before: installations)
    }

    /// Interpreters a host's hook this run writes needs that do not run.
    /// Each is probed once, and only when some such host needs it; the hook
    /// writes then bake the path that probe found.
    private static func pinInterpreters(
        installations: HostAdapterInstallationSnapshot,
        offHosts: Set<HookHost>,
        force: Bool,
        env: inout SetupEnvironment
    ) -> Set<String> {
        let needed = Set(HookHost.setupSlotOrder.compactMap { host -> String? in
            guard offHosts.contains(host) == false,
                  installations.installation(for: host).wouldWrite(force: force)
            else {
                return nil
            }
            return AdapterRuntime.interpreter(for: host)
        })
        var resolved: [String: String] = [:]
        for name in needed {
            resolved[name] = env.resolveInterpreter(name)
        }
        let pinned = resolved
        env.resolveInterpreter = { pinned[$0] }
        return needed.filter { pinned[$0] == nil }
    }

    static func inspectInstallations(
        layout: OwnedPaths,
        env: SetupEnvironment
    ) throws(SetupError) -> HostAdapterInstallationSnapshot {
        do {
            return try HostAdapterInstallation.inspect(
                paths: layout,
                pathEntries: env.pathEntries,
                fileManager: env.fileManager
            )
        } catch let error as HostAdapterResourceError {
            throw SetupError(adapterResourceFailure: error)
        } catch {
            throw SetupError.inspectionFailed
        }
    }

    static func uninstall(
        _ env: SetupEnvironment,
        removeModels: Bool = false,
        purge: Bool = false,
        appearance: CLIAppearance = .robot,
        clock: any SetupCeremonyClock = ZeroSetupCeremonyClock(),
        animate: Bool = false,
        write: (@Sendable (String) -> Void)? = nil,
        askDelete: (() -> Bool)? = nil,
        startedAt: Date? = nil
    ) -> SetupOutcome {
        if case .pretty(let palette) = appearance {
            return prettyUninstall(
                env, removeModels: removeModels, purge: purge, palette: palette, animate: animate, write: write,
                askDelete: askDelete, startedAt: startedAt ?? Date())
        }
        do {
            let formatted = try uninstallPerform(
                env,
                removeModels: removeModels,
                purge: purge,
                appearance: appearance,
                clock: clock,
                animate: animate,
                write: write
            )
            if formatted.ownedPathStillExists {
                var failure = failureOutcome(.ownedPathStillExists, command: .uninstall)
                failure.stderr += formatted.leftovers.note
                return failure
            }
            let note = keptModelsNote(
                layout: OwnedPaths(home: env.home), files: FileOps(fileManager: env.fileManager))
            return SetupOutcome(
                stdout: formatted.text,
                stderr: note + formatted.leftovers.note,
                exitCode: formatted.leftovers.purgeFailed ? EX_UNAVAILABLE : 0,
                emitted: formatted.emitted
            )
        } catch {
            return failureOutcome(error, command: .uninstall)
        }
    }
}

