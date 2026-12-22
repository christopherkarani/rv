import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVMCP
import RVPolicy
import RVPresentation
import RVService

/// Reads what `rv hooks` shows. Changes nothing.
enum HooksRead {
    static func facts(
        _ env: SetupEnvironment, now: Date = Date(), calendar: Calendar = .current, boxes: [String: Int] = [:]
    ) throws(SetupError) -> HooksFacts {
        let installations = try SetupRun.inspectInstallations(layout: OwnedPaths(home: env.home), env: env)
        let configDirectory = RVPolicyPaths.configDirectory(home: env.home)
        let remembered = WiredAgentsRecord(configDirectory: configDirectory).read()
        let lifted = installations.rewiring(
            remembered: remembered, exists: { env.fileManager.fileExists(atPath: $0) })
        let stored = HostModeStore(configDirectory: configDirectory).readGuardConfig()
        let config = stored ?? .empty
        let proofs = HookProofTimes(configDirectory: configDirectory).read()
        let calls = calls(configDirectory: configDirectory, now: now, calendar: calendar)
        let agents = HookHost.allCases.map { host in
            HooksFacts.Agent(
                host: host, wiring: lifted.state(for: host),
                mode: HostModeRun.effectiveMode(
                    stored: config.hosts[host], guardMode: GuardModeResolution.resolveStored(config, host: nil)),
                timedWatch: config.timedWatch(for: host, at: now),
                agentBlock: config.temporaryBlock(for: host, at: now),
                proof: proofs[host], lastCall: calls[host]?.last, today: calls[host]?.today ?? .init())
        }
        return HooksFacts(
            agents: agents, observesAll: ObserveRun.observing(env), pause: config.activePause(at: now),
            teamPin: env.managedEnforce(env.home), boxes: boxes, configUnreadable: stored == nil)
    }

    /// Each agent's newest real call and today's tally, from rvd's decision
    /// log. rv's own proof and speed calls are left out.
    static func calls(
        configDirectory: URL, now: Date, calendar: Calendar
    ) -> [HookHost: (last: Date, today: HooksFacts.Tally)] {
        guard DecisionLog.isEnabled(inConfigDirectory: configDirectory) else { return [:] }
        let start = calendar.startOfDay(for: now)
        var found: [HookHost: (last: Date, today: HooksFacts.Tally)] = [:]
        for record in DecisionLog(configDirectory: configDirectory)
            .records(since: now.addingTimeInterval(-RVHistory.maxAge), now: now) {
            guard case .hook(let host) = record.host, record.tag != DecisionRecord.doctorTag,
                  StatusCommandProof.isProof(record.session) == false
            else { continue }
            var entry = found[host] ?? (record.time, HooksFacts.Tally())
            entry.last = max(entry.last, record.time)
            if record.time >= start {
                switch record.verdict {
                case .allowed:
                    entry.today.ran += 1
                    if let wouldBe = record.wouldBe, wouldBe.isLeanCut == false { entry.today.wouldStop += 1 }
                case .denied, .refused:
                    entry.today.stopped += 1
                }
            }
            found[host] = entry
        }
        return found
    }

    /// Agents in open boxes now, by the box's own agent name.
    static func runningBoxes(home: HomeDirectory) -> [String: Int] {
        #if os(macOS)
        BoxRun.listings(home: home).filter { $0.state == .open }.flatMap(\.agents)
            .reduce(into: [:]) { $0[$1.agent, default: 0] += 1 }
        #else
        [:]
        #endif
    }

    /// What the agent page adds to the board's facts.
    static func page(_ host: HookHost, env: SetupEnvironment, now: Date) -> HooksPage.Extras {
        let configDirectory = RVPolicyPaths.configDirectory(home: env.home)
        var extras = HooksPage.Extras(settingsPath: settingsPath(host, env: env))
        if let protected = try? ProtectView.overview(home: env.home, onPath: { _ in false }) {
            extras.stops = (protected.fromTheStart + protected.added).map(\.name)
            extras.rules = protected.rules.count
        }
        if let mcpHost = mcpHost(host) {
            let environment = MCPEnvironment.live(home: env.home)
            if case .success(let bound) = MCPRun.boundConfiguration(environment) {
                let rows = MCPRun.report(
                    environment, project: nil, configuration: bound.configuration,
                    rvExecutable: MCPExecutable.currentPath()
                ).rows.filter { $0.host == mcpHost.rawValue }
                let reached = MCPGlance.reached(
                    rows, configuration: bound.configuration,
                    switches: MCPSwitches.load(configDirectory: configDirectory) ?? MCPSwitches(),
                    app: MCPClientName.word(mcpHost.rawValue))
                extras.mcpThroughRV = reached.throughRV
                extras.mcpDirect = reached.direct
            }
        }
        if let secrets = try? SecretsConfiguration.load(configDirectory: configDirectory).get() {
            extras.keys = secrets.secrets.filter { $0.stages(forAgent: host.rawValue) }.map(\.name).sorted()
        }
        let subjects = Set(["hosts", "temporary_blocks", GuardConfig.timedWatchesKey].map { "guard.\($0).\(host.rawValue)" })
        extras.changes = AuditLedger(configDirectory: configDirectory)
            .events(AuditFilter(since: now.addingTimeInterval(-RVHistory.maxAge), kinds: [AuditEventKind.configChanged.rawValue]))
            .filter { subjects.contains($0.subject ?? "") }
            .map { HooksPage.Change(at: $0.time, to: $0.detail["new"] ?? "", owner: $0.detail["authorized_by"].map { $0 != "none" } ?? false) }
        return extras
    }

    private static func mcpHost(_ host: HookHost) -> MCPHost? {
        switch host {
        case .claude: .claudeCode
        case .cursor: .cursor
        case .codex: .codex
        case .opencode: .opencode
        case .antigravity: .antigravity
        case .muse: .muse
        case .grok, .pi, .openclaw, .hermes: nil
        }
    }

    private static func settingsPath(_ host: HookHost, env: SetupEnvironment) -> String {
        let path = OwnedPaths(home: env.home).hostAdapters.first { $0.host == host }?.destination ?? ""
        let home = env.home.rawValue + "/"
        return path.hasPrefix(home) ? "~/" + path.dropFirst(home.count) : path
    }
}

/// rv's own proof calls, by session, as `rv status` leaves them out.
private enum StatusCommandProof {
    static func isProof(_ session: String?) -> Bool {
        session?.hasPrefix(HookProof.sessionPrefix) == true
    }
}
