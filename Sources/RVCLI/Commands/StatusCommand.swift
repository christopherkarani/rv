import Foundation
import RVDomain
import RVHistory
import RVHooks
import RVIsolation
import RVPolicy
import RVPresentation
import RVService
import RVTheme
import RVTUI

/// Bare `rv` on a terminal: who's covered, today, the last stop, secrets
/// and console (Q3). Pipes and scripts never get here; `rv/main.swift`
/// prints help for them. Every read is local and quick: one rvd snapshot
/// (no pack compile), the host files, the denial ledger, and secret names.
/// No secret value is ever read: only `secrets.json`'s names are counted.
public enum BareStatus {
    /// Prints the status to stdout. Exits 0 whatever it finds: it answers a
    /// question, it is not a check (`rv doctor` is the check).
    public static func run(json: Bool = false) async {
        let ctx = CommandContext.current(command: "rv", json: json, robot: false, plain: false, noColor: false)
        guard let home = ctx.home else {
            _ = HelpDispatch.tryEmit(arguments: [])
            return
        }
        let inputs = await StatusRun.gather(
            home: home,
            client: ServiceClient.probing(home: home),
            environment: CLIProcess.environment()
        )
        if json {
            let model = StatusViewModel(inputs, now: Date(), calendar: .current)
            ctx.writeStdout(((try? RobotJSON.encode(StatusRobotPayload(model, inputs: inputs))) ?? "{}") + "\n")
            return
        }
        var shown = inputs
        shown.folder = StatusRun.folder(FileManager.default.currentDirectoryPath, home: home)
        ctx.writeStdout(StatusRun.text(
            shown, palette: ctx.appearance.palette, width: terminalColumns(isTerminal: CLIProcess.stdoutIsTTY())))
        // What rv's keeper healed, or found waiting, since the person last looked.
        let since = DoctorHistoryRun.sinceBlock(
            home: home, now: Int64(Date().timeIntervalSince1970), palette: ctx.appearance.palette)
        if since.isEmpty == false { ctx.writeStdout("\n" + PrettyWriter.join(since)) }
        #if os(macOS)
        // Boxes on now, and the ones rv ended while you were away.
        let boxes = BoxEnd.bareBlock(home: home, palette: ctx.appearance.palette)
        if boxes.isEmpty == false { ctx.writeStdout("\n" + PrettyWriter.join(boxes)) }
        #endif
    }
}

enum StatusRun {
    static func text(
        _ inputs: StatusInputs, now: Date = Date(), calendar: Calendar = .current,
        palette: Palette, width: Int = 80
    ) -> String {
        PrettyWriter.join(StatusRenderer().render(
            StatusViewModel(inputs, now: now, calendar: calendar), palette: palette, width: width))
    }

    /// `~/code/app` for a folder under home, made safe to print.
    static func folder(_ path: String, home: HomeDirectory) -> String {
        let root = home.rawValue.hasSuffix("/") ? String(home.rawValue.dropLast()) : home.rawValue
        let shown: String
        if root.count > 1, path == root {
            shown = "~"
        } else if root.count > 1, path.hasPrefix(root + "/") {
            shown = "~" + path.dropFirst(root.count)
        } else {
            shown = path
        }
        return DisplayedText.field(shown)
    }

    /// Reads everything bare `rv` shows. rvd's snapshot runs while the
    /// files are read.
    static func gather(
        home: HomeDirectory,
        client: ServiceClient,
        environment: [String: String],
        fileManager: FileManager = .default,
        now: Date = Date()
    ) async -> StatusInputs {
        async let diagnostics = client.diagnostics(checkingLocalPacks: false)
        let paths = OwnedPaths(home: home)
        let configDirectory = RVPolicyPaths.configDirectory(home: home)
        let pathEntries = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let agents = wiredAgents(home: home, paths: paths, pathEntries: pathEntries, fileManager: fileManager)
        let recorded = DenialLedgerPreferences.isEnabled(inConfigDirectory: configDirectory)
        // The week row reads the same rows as today's, six days further back.
        let events = recorded
            ? todayEvents(configDirectory: configDirectory, home: home, now: now, days: StatusViewModel.weekDays)
            : []
        let secrets = (try? SecretsConfiguration.load(configDirectory: configDirectory).get())?.secrets.count ?? 0
        let console = consoleConnected(home: home, configDirectory: configDirectory, fileManager: fileManager)
        let health = ServiceHealth.inspect(
            await diagnostics,
            launchAgentInstalled: fileManager.fileExists(atPath: paths.evaluateServiceFile),
            launchAgentLoaded: false
        )
        return StatusInputs(
            version: ProductVersion.semver,
            service: service(health),
            agents: agents,
            events: events,
            eventsRecorded: recorded,
            secrets: secrets,
            consoleConnected: console,
            weekRecap: WeekRecapSetting.isOn(inConfigDirectory: configDirectory),
            observingAll: ManagedGate.pinsEnforce(home: home) == false && ObserveAllSwitch.isOn(home: home),
            auto: auto(home: home, paths: paths, fileManager: fileManager, now: now),
            spent: BudgetRun.statusSpent(BudgetRun.read(.live(home: home)).spend)
        )
    }

    /// The `auto` row: nil where the judge cannot run (no `rv-judge`, Linux).
    static func auto(home: HomeDirectory, paths: OwnedPaths, fileManager: FileManager, now: Date) -> StatusAuto? {
        #if os(macOS)
        guard fileManager.isExecutableFile(atPath: SetupRun.judgeExecutable(rvdPath: paths.localRvd)) else { return nil }
        switch AutoRun.state(GuardConfig.read(home: home)) {
        case .on:
            let stops = AutoRun.activity(home: home, since: nil, now: now, timeZone: .current).stops.count
            return .on(stoppedToday: stops)
        case .watching: return .watching
        case .off: return .off
        }
        #else
        return nil
        #endif
    }

    static func service(_ health: ServiceHealth) -> StatusService {
        switch health {
        case .reachable: .running
        case .notInstalled: .notInstalled
        case .down, .skew, .requestFailed: .down
        }
    }

    /// Wired agents and the mode rvd applies to each. The CLI's own
    /// environment is left out: `RV_GUARD_MODE` here says nothing about
    /// rvd's, and status must never claim guarding it cannot see.
    static func wiredAgents(
        home: HomeDirectory, paths: OwnedPaths, pathEntries: [String], fileManager: FileManager
    ) -> [HookHost: GuardMode] {
        guard let snapshot = try? HostAdapterInstallation.inspect(
            paths: paths, pathEntries: pathEntries, fileManager: fileManager
        ) else { return [:] }
        let config = GuardConfig.read(home: home)
        let pinned = ManagedGate.pinsEnforce(home: home)
        // `rv observe on`: every agent is watched, whatever its host mode,
        // read the way rvd and the hook read it.
        let observingAll = pinned == false && ObserveAllSwitch.isOn(home: home)
        var agents: [HookHost: GuardMode] = [:]
        for host in HookHost.setupSlotOrder where snapshot.installation(for: host).state == .wired {
            agents[host] = mode(config, host: host, pinnedByOrganization: pinned, observingAll: observingAll)
        }
        return agents
    }

    /// The mode rvd applies to `host`: an organization gate pins enforce,
    /// as `rv host list` shows it; `rv observe on` watches every host;
    /// otherwise the config's own mode.
    static func mode(
        _ config: GuardConfig, host: HookHost, pinnedByOrganization: Bool, observingAll: Bool = false
    ) -> GuardMode {
        if pinnedByOrganization { return .enforce }
        if observingAll { return .observe }
        return GuardModeResolution.resolve(config, host: host, environment: [:])
    }

    /// A ledger row as status shows it: the rule, or the tool and its
    /// redacted path. The ledger holds no argv, so no command text (and no
    /// secret in one) can reach the screen from here.
    /// Today's stops and would-stops, read as `rv log` reads them: from
    /// rvd's decision log when it is there (the whole day, not the
    /// ledger's last 200 rows), the ledger adding only rows the log lacks.
    /// rv doctor's own probe rows (`DecisionRecord.doctorTag`) and the
    /// commands the lean list let run are left out.
    /// `days` above 1 reads that many days back (today counts as one), for
    /// the week row: the same byte-filtered scan of the day files.
    static func todayEvents(
        configDirectory: URL, home: HomeDirectory, now: Date, calendar: Calendar = .current, days: Int = 1
    ) -> [StatusEvent] {
        let startOfToday = calendar.startOfDay(for: now)
        let since = calendar.date(byAdding: .day, value: -(max(1, days) - 1), to: startOfToday) ?? startOfToday
        var decisions = LogRun.decisionLog(
            configDirectory: configDirectory, since: since, now: now)
        // A probe row's ledger twin shares its id; drop both, or the
        // ledger would add back what the log left out.
        let isProbe = { (record: DecisionRecord) in
            record.tag == DecisionRecord.doctorTag || isProofSession(record.session)
        }
        let probes = Set(decisions?.records.filter(isProbe).compactMap(\.id) ?? [])
        decisions?.records.removeAll(where: isProbe)
        let ledger = DenialLedger(configDirectory: configDirectory).records(asOf: now)
            .filter { record in record.id.map(probes.contains) != true && isProofSession(record.session) == false }
        // Status names a Bash row by its rule's harm, never its command, so
        // the command is not redacted: over a week of would-stops that took
        // 27 s (22 Dec).
        let entries = LogSources.entries(
            ledger: ledger, decisions: decisions, home: HomePath(validating: home.rawValue), leanCuts: false,
            commands: false)
        return entries.map(event)
    }

    /// rv's own proof call (`HookProof`): doctor and setup send `rm -rf ~`
    /// under a `rv-proof-` session. Before doctor skipped the proof while
    /// observing, each one logged a would-stop; they are rv's, not the
    /// agent's, so the count leaves them out. Display only: rv log keeps them.
    static func isProofSession(_ session: String?) -> Bool {
        session?.hasPrefix(HookProof.sessionPrefix) == true
    }

    /// A `rv log` row as bare `rv` reads it.
    static func event(_ entry: LogEntry) -> StatusEvent {
        let what = entry.tool == LedgerTool.bash.rawValue
            ? DisplayedText.field(RuleID(rawValue: entry.rule).flatMap(statusHarm) ?? entry.rule)
            : entry.tool + " " + DisplayedText.field(entry.target)
        return StatusEvent(
            time: entry.time, agent: entry.agent, stopped: entry.stopped,
            isJudgeNote: entry.stopped == false && entry.isJudge, what: what)
    }

    static func event(_ record: DenialLedgerRecord) -> StatusEvent {
        let what: String
        switch record.tool {
        case .bash:
            // The harm the stop card leads with, not the rule id (N15).
            what = DisplayedText.field(statusHarm(record.ruleID) ?? record.ruleID.rawValue)
        case .file:
            what = record.tool.rawValue + " " + DisplayedText.field(record.path)
        }
        return StatusEvent(
            time: record.timestamp,
            agent: record.host.rawValue,
            stopped: record.observed == false,
            isJudgeNote: record.observed && record.category == .pack(.coreJudge),
            what: what
        )
    }

    /// What a stop of `rule` would have done, in the stop card's words:
    /// the pack or rv's own harm, or rv's reason for a command it could
    /// not judge. Nil for a rule that names no harm (its id is shown).
    static func statusHarm(_ rule: RuleID) -> String? {
        if let harm = StopVoice.live.advice(rule)?.harm { return harm }
        let id = rule.rawValue
        if id.hasSuffix("selfProtection") || id.hasSuffix(":home-rv-config") { return "touches rv's own files" }
        if id.hasPrefix("rv.indeterminate") { return "runs something rv can't read" }
        return nil
    }

    /// The console counts as connected once audit forwarding is installed
    /// (the LaunchAgent) or has run (a cursor under `audit-forward/`).
    static func consoleConnected(home: HomeDirectory, configDirectory: URL, fileManager: FileManager) -> Bool {
        let agent = URL(fileURLWithPath: home.rawValue, isDirectory: true)
            .appendingPathComponent("Library/LaunchAgents/\(AuditForwardInstall.label).plist")
        if fileManager.fileExists(atPath: agent.path) { return true }
        let state = AuditForwardRun.stateDirectory(configDirectory)
        let files = (try? fileManager.contentsOfDirectory(atPath: state.path)) ?? []
        return files.contains { $0.hasSuffix(".json") }
    }
}

/// `rv status --json` (the one look's agent contract): the status lines'
/// facts, and the next step with whether it needs the person.
struct StatusRobotPayload: Encodable {
    var schema = "rv.status.v1"
    var version: String
    var service: String
    var agents: [String: String]
    var observingAll: Bool
    var today: Today
    var last: Last?
    var keys: Int
    var consoleConnected: Bool
    /// Stops and would-stops a day, the last 7 days, today last.
    var week: [Int]
    var next: Next

    // rv's JSON keys are snake_case (`pack_id`, `next_action`), and
    // docs/cli-style.md names the next step's `needs_you`.
    enum CodingKeys: String, CodingKey {
        case schema, version, service, agents, today, week, last, keys, next
        case observingAll = "observing_all"
        case consoleConnected = "console_connected"
    }

    struct Today: Encodable {
        var recorded: Bool
        var checked: Int?
        var stopped: Int
        var wouldStop: Int

        enum CodingKeys: String, CodingKey {
            case recorded, checked, stopped
            case wouldStop = "would_stop"
        }
    }

    struct Last: Encodable {
        var age: String
        var agent: String
        var what: String
        var verdict: String
    }

    struct Next: Encodable {
        var say: String
        var command: String
        var needsYou: Bool

        enum CodingKeys: String, CodingKey {
            case say, command
            case needsYou = "needs_you"
        }
    }

    init(_ model: StatusViewModel, inputs: StatusInputs) {
        version = model.version
        switch inputs.service {
        case .running: service = "running"
        case .down: service = "down"
        case .notInstalled: service = "not_installed"
        }
        agents = Dictionary(uniqueKeysWithValues: inputs.agents.map { ($0.key.rawValue, $0.value.rawValue) })
        observingAll = model.observingAll
        today = Today(
            recorded: model.eventsRecorded, checked: model.commandsChecked,
            stopped: model.stoppedToday, wouldStop: model.wouldStopToday)
        last = model.last.map {
            Last(age: $0.age, agent: $0.agent, what: $0.what, verdict: $0.verdict == .stopped ? "stopped" : "would_stop")
        }
        keys = model.secrets
        consoleConnected = model.consoleConnected
        week = model.week
        next = Next(say: model.next.hint, command: model.next.command, needsYou: model.next.command.hasPrefix("rv setup"))
    }
}
