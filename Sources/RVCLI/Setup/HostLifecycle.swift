import Foundation
import RVDomain
import RVPresentation
import RVService
import RVPolicy

enum HostAttachOutcome: Equatable, Sendable {
    case occupied
    /// `agentSkillNote` names a skill rv kept or could not write; the hook
    /// is wired either way.
    case wired(wrote: Bool, agentSkillNote: AgentSkillNote? = nil)
}

struct UninstallHostResult: Equatable, Sendable {
    var removedHosts: Set<HookHost>
    var occupiedHosts: Set<HookHost>
    var removedPaths: [String]
}

/// Watches setup's two long phases, starting rvd and then guarding the
/// agents, so a screen can paint each as it runs. The plan's order is
/// unchanged: no agent's hook is written before `serviceEnded(nil)`.
protocol SetupPhases {
    mutating func serviceStarting()
    /// nil: the service step finished (rvd answered, or this run does not
    /// manage it). Otherwise the error setup is about to throw.
    mutating func serviceEnded(_ failure: SetupError?)
    mutating func agentsStarting()
}

/// No screen: robot output, tests, `rv host mode`.
struct QuietSetupPhases: SetupPhases {
    mutating func serviceStarting() {}
    mutating func serviceEnded(_ failure: SetupError?) {}
    mutating func agentsStarting() {}
}

/// Applies an executable attach or detach plan. Artifact policy lives on the
/// table; this type folds it.
enum HostLifecycle {
    static func attach(
        _ plan: SetupWorkPlan,
        env: SetupEnvironment,
        layout: OwnedPaths,
        files: FileOps
    ) throws(SetupError) -> SetupReport {
        var quiet = QuietSetupPhases()
        return try attach(plan, env: env, layout: layout, files: files, phases: &quiet)
    }

    static func attach<Phases: SetupPhases>(
        _ plan: SetupWorkPlan,
        env: SetupEnvironment,
        layout: OwnedPaths,
        files: FileOps,
        phases: inout Phases
    ) throws(SetupError) -> SetupReport {
        var slots = SetupSlotSnapshot(
            grok: .skipped,
            pi: .skipped,
            openCode: .skipped,
            claude: .skipped,
            openClaw: .skipped,
            hermes: .skipped,
            codex: .skipped,
            cursor: .skipped,
            antigravity: .skipped,
            muse: .skipped,
            wrote: []
        )
        var serviceSkippedMissingRvd: String?
        var serviceStartedDirectly = false
        var judgeAgent: JudgeAgentProblem?
        var runtimeMissing: [String: [HookHost]] = [:]
        var agentSkillNotes: [AgentSkillNote] = []

        func apply(_ step: SetupWorkStep) throws(SetupError) {
            switch step {
            case .createConfigDirectory:
                do {
                    try files.createDirectory(atPath: layout.configDirectory)
                } catch {
                    throw SetupError.configDirectoryCreateFailed
                }
            case .skipLaunchAgent:
                // Only a run that owns the real supervisor can prove rvd
                // answers; an isolated HOME keeps the warning instead.
                guard env.managesService else {
                    serviceSkippedMissingRvd = env.rvdPath
                    break
                }
                throw SetupError.serviceDown(
                    .rvdMissing(env.rvdPath), alreadyWired: plan.alreadyWired, observing: observing(env))
            case .writeLaunchAgent:
                do {
                    (serviceStartedDirectly, judgeAgent) = try startService(env: env, layout: layout, files: files)
                } catch {
                    throw SetupError.serviceDown(error, alreadyWired: plan.alreadyWired, observing: observing(env))
                }
            case .skipUndetected, .skipOff:
                break
            case .skipRuntimeMissing(let host, let interpreter):
                runtimeMissing[interpreter, default: []].append(host)
            case .skipOccupied(let host):
                slots.assign(.occupied, to: host)
            case .forceClearThenWrite(let write), .write(let write):
                switch try perform(write, env: env, layout: layout, files: files) {
                case .occupied:
                    slots.assign(.occupied, to: write.host)
                case .wired(let wrote, let agentSkillNote):
                    if let agentSkillNote {
                        agentSkillNotes.append(agentSkillNote)
                    }
                    if wrote {
                        slots.wrote.insert(write.host)
                    }
                    slots.assign(.wired, to: write.host)
                }
            }
        }

        var phase = 0  // 0 before the service, 1 in it, 2 in the agents
        for step in plan.steps {
            if step.isServiceStep {
                if phase == 0 {
                    phases.serviceStarting()
                    phase = 1
                }
            } else if phase < 2 {
                if phase == 1 { phases.serviceEnded(nil) }
                phases.agentsStarting()
                phase = 2
            }
            do {
                try apply(step)
            } catch {
                if phase == 1 { phases.serviceEnded(error) }
                throw error
            }
        }
        if phase == 1 { phases.serviceEnded(nil) }

        var report = SetupReport(
            grok: slots.grok,
            pi: slots.pi,
            openCode: slots.openCode,
            claude: slots.claude,
            openClaw: slots.openClaw,
            hermes: slots.hermes,
            codex: slots.codex,
            cursor: slots.cursor,
            antigravity: slots.antigravity,
            muse: slots.muse,
            wrote: slots.wrote
        )
        report.serviceSkippedMissingRvd = serviceSkippedMissingRvd
        report.serviceStartedDirectly = serviceStartedDirectly
        report.judgeAgent = judgeAgent
        report.unwiredForMissingInterpreter = runtimeMissing
        report.agentSkillNotes = agentSkillNotes
        env.installAnalytics.captureInstall(hosts: InstallAnalyticsHosts.from(report.slots))
        // Lost-hook memory: best effort, as it only ever adds a finding.
        let record = WiredAgentsRecord(configDirectory: URL(fileURLWithPath: layout.configDirectory, isDirectory: true))
        try? record.remember(Set(HookHost.setupSlotOrder.filter { report.slots.kind(for: $0) == .wired }))
        // rv's keeper watches the wired agents' settings files.
        SetupRun.writeKeeperAgent(env: env, layout: layout, files: files, hosts: record.read())
        return report
    }

    private static func observing(_ env: SetupEnvironment) -> Bool {
        env.observing.isMachineWide
    }

    /// Installs and starts the service, then waits (bounded) for rvd to
    /// answer. Throws before any host is wired when it does not. `direct`
    /// is true when rvd was started without a supervisor (Linux, no systemd
    /// user manager); `judge` says why the judge pool agent is not running.
    private static func startService(
        env: SetupEnvironment,
        layout: OwnedPaths,
        files: FileOps
    ) throws(SetupError) -> (direct: Bool, judge: JudgeAgentProblem?) {
        var direct = false
        var judge: JudgeAgentProblem?
        if env.managesService {
            SetupRun.clearStartupBackoff(env)
        }
        switch env.supervisor {
        case .launchd:
            // The judge agent first: rvd's first judged call finds it.
            judge = SetupRun.writeJudgeLaunchAgent(env: env, layout: layout, files: files)
            try SetupRun.writeLaunchAgent(env: env, layout: layout, files: files)
            try SetupRun.writeCustodianLaunchAgent(env: env, layout: layout, files: files)
        case .systemdUser:
            direct = try SetupRun.writeSystemdUserUnit(env: env, layout: layout, files: files) == .direct
        }
        guard env.managesService else { return (direct, judge) }
        guard env.serviceAnswers() else {
            throw direct
                ? SetupError.directRvdNotAnswering(
                    rvdPath: env.rvdPath, logPath: RVDLogFile.path(home: env.home.rawValue))
                : SetupError.serviceNotAnswering(env.supervisor)
        }
        return (direct, judge)
    }

    static func perform(
        _ write: HostAttachWrite,
        env: SetupEnvironment,
        layout: OwnedPaths,
        files: FileOps
    ) throws(SetupError) -> HostAttachOutcome {
        switch write.prelude {
        case .none:
            break
        case .backupAndClearOwnedPath:
            do {
                try files.backupAndClearOwnedPath(write.destination)
            } catch {
                throw SetupError.hostHookClearFailed(write.host)
            }
        case .occupiedIfDestinationSymlink:
            if files.isSymbolicLink(write.destination) {
                return .occupied
            }
        }

        let existing: Data?
        switch write.existing {
        case .use(let data):
            existing = data
        case .useOrReread(let data):
            existing = data ?? files.readData(write.destination)
        case .reread:
            existing = files.readData(write.destination)
        case .noneAfterClear:
            existing = nil
        }

        let wrote = try SetupRun.writeArtifacts(
            write,
            existingData: existing,
            env: env,
            layout: layout,
            files: files
        )
        guard let skill = write.agentSkill else { return .wired(wrote: wrote) }
        // After the hook: the skill only describes a gate that is in place.
        // Nothing here throws: a skill problem must not stop later hosts
        // from being wired.
        switch AgentSkill.install(at: skill, files: files) {
        case .wrote:
            return .wired(wrote: true)
        case .unchanged:
            return .wired(wrote: wrote)
        case .keptForeign:
            return .wired(wrote: wrote, agentSkillNote: .kept(path: skill))
        case .writeFailed(let reason):
            return .wired(wrote: wrote, agentSkillNote: .writeFailed(path: skill, reason: reason))
        }
    }

    /// Removes rv-owned hook artifacts. `only` scopes it to some hosts
    /// (`rv host mode <host> off`); nil is every host (`rv uninstall`).
    static func detach(
        installations: HostAdapterInstallationSnapshot,
        env: SetupEnvironment,
        layout: OwnedPaths,
        files: FileOps,
        only: Set<HookHost>? = nil
    ) throws(SetupError) -> UninstallHostResult {
        var removedHosts: Set<HookHost> = []
        var occupiedHosts: Set<HookHost> = []
        var removedPaths: [String] = []
        var hostOfPath: [String: HookHost] = [:]
        var stripOpenCodeAsk = false
        var emptyDirectories: [String] = []

        // While rv's plugin is still there: an agent may refuse to change
        // the settings of one that is gone.
        env.forgetPlugins(HookHost.setupSlotOrder.filter { host in
            (only?.contains(host) ?? true) && installations.installation(for: host).uninstallPlan == .remove
        })
        for owned in layout.hostAdapters where only?.contains(owned.host) ?? true {
            let write = HostArtifacts.detach(host: owned.host, layout: layout)
            emptyDirectories.append(contentsOf: write.alwaysEmptyDirectories)
            switch installations.installation(for: owned.host).uninstallPlan {
            case .remove:
                let enacted = try enact(write.remove, files: files)
                removedPaths.append(contentsOf: enacted.removedPaths)
                for path in enacted.removedPaths { hostOfPath[path] = owned.host }
                emptyDirectories.append(contentsOf: enacted.emptyDirectories)
                stripOpenCodeAsk = stripOpenCodeAsk || enacted.stripOpenCodeAsk
                if write.removedOnlyWhenChanged == false || enacted.changed {
                    removedHosts.insert(owned.host)
                }
            case .leaveOccupied:
                let enacted = try enact(write.leaveOccupied, files: files)
                removedPaths.append(contentsOf: enacted.removedPaths)
                for path in enacted.removedPaths { hostOfPath[path] = owned.host }
                emptyDirectories.append(contentsOf: enacted.emptyDirectories)
                stripOpenCodeAsk = stripOpenCodeAsk || enacted.stripOpenCodeAsk
                if write.removedOnlyWhenChanged {
                    if enacted.changed {
                        removedHosts.insert(owned.host)
                    } else {
                        occupiedHosts.insert(owned.host)
                    }
                } else {
                    occupiedHosts.insert(owned.host)
                }
            case .skip:
                // No hook left to remove, but a skill from an earlier
                // wiring may still be there.
                let enacted = try enact(write.remove.filter(\.runsWithoutAHook), files: files)
                removedPaths.append(contentsOf: enacted.removedPaths)
                for path in enacted.removedPaths { hostOfPath[path] = owned.host }
                emptyDirectories.append(contentsOf: enacted.emptyDirectories)
            }
        }

        // One left behind stops an uninstall here, with rv still whole.
        for path in removedPaths {
            guard let host = hostOfPath[path] else { continue }
            try SetupRun.removeHookFile(path, of: host, files: files)
        }
        // Lost-hook memory: an agent rv unwired, or every agent at
        // uninstall, is no longer one rv set up.
        let record = WiredAgentsRecord(configDirectory: URL(fileURLWithPath: layout.configDirectory, isDirectory: true))
        if let only { try? record.forget(only) } else { record.forgetAll() }
        if stripOpenCodeAsk {
            try SetupRun.stripOpenCodeAskPlugin(layout: layout, files: files)
        }
        for directory in emptyDirectories {
            files.removeDirectoryIfEmpty(atPath: directory)
        }

        return UninstallHostResult(
            removedHosts: removedHosts,
            occupiedHosts: occupiedHosts,
            removedPaths: removedPaths
        )
    }

    private struct DetachEnactment {
        var removedPaths: [String] = []
        var emptyDirectories: [String] = []
        var stripOpenCodeAsk = false
        var changed = false
    }

    private static func enact(
        _ operations: [HostDetachOperation],
        files: FileOps
    ) throws(SetupError) -> DetachEnactment {
        var enacted = DetachEnactment()
        for operation in operations {
            switch operation {
            case .removeFile(let path):
                enacted.removedPaths.append(path)
            case .removeClaudeRVHooks(let path):
                if try SetupRun.removeClaudeRVHooks(at: path, files: files) {
                    enacted.changed = true
                }
            case .stripClaudeFingerprintLeavingOccupied(let path):
                if try SetupRun.stripClaudeFingerprintLeavingOccupied(at: path, files: files) {
                    enacted.changed = true
                }
            case .removeAntigravityRVHooks(let path):
                if try SetupRun.removeAntigravityRVHooks(at: path, files: files) {
                    enacted.changed = true
                }
            case .stripAntigravityFingerprintLeavingOccupied(let path):
                if try SetupRun.stripAntigravityFingerprintLeavingOccupied(at: path, files: files) {
                    enacted.changed = true
                }
            case .removeCodexRVHooks(let path):
                _ = try SetupRun.removeCodexRVHooks(at: path, files: files)
            case .removeCursorRVHooks(let path):
                _ = try SetupRun.removeCursorRVHooks(at: path, files: files)
            case .removeMuseSettingsKey(let settingsPath, let hooksPath):
                _ = try SetupRun.removeMuseSettingsKey(
                    at: settingsPath,
                    hooksPath: hooksPath,
                    files: files
                )
            case .stripOpenCodeAskPlugin:
                enacted.stripOpenCodeAsk = true
            case .removeEmptyDirectory(let path):
                enacted.emptyDirectories.append(path)
            case .removeAgentSkill(let path):
                // Not `changed`: the skill never decides whether a host's
                // hook was removed or left occupied.
                if AgentSkill.isOwned(at: path, files: files) {
                    enacted.removedPaths.append(path)
                    enacted.emptyDirectories.append(contentsOf: AgentSkill.emptyDirectories(after: path))
                }
            case .removeLegacyPiGuard(let path):
                // rv's own leftover whatever state the package is in.
                if PiLegacyGuard.isRVs(files.readData(path)) {
                    enacted.removedPaths.append(path)
                }
            }
        }
        return enacted
    }
}

private extension SetupWorkStep {
    /// The steps that start rvd; every other step guards an agent.
    var isServiceStep: Bool {
        switch self {
        case .createConfigDirectory, .writeLaunchAgent, .skipLaunchAgent: true
        default: false
        }
    }
}

private extension HostDetachOperation {
    /// rv's own files that outlive the hook: the agent skill and Pi's old
    /// single-file guard.
    var runsWithoutAHook: Bool {
        switch self {
        case .removeAgentSkill, .removeLegacyPiGuard: return true
        default: return false
        }
    }
}

private extension SetupSlotSnapshot {
    mutating func assign(_ kind: SetupSlotKind, to host: HookHost) {
        switch host {
        case .grok: grok = kind
        case .pi: pi = kind
        case .opencode: openCode = kind
        case .claude: claude = kind
        case .openclaw: openClaw = kind
        case .hermes: hermes = kind
        case .codex: codex = kind
        case .cursor: cursor = kind
        case .antigravity: antigravity = kind
        case .muse: muse = kind
        }
    }
}
