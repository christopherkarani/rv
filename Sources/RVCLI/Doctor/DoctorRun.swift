import Foundation
import RVDomain
import RVHistory
import RVIPC
import RVPolicy
import RVPresentation
import RVService
import RVTUI
import RVTheme
#if os(macOS) || os(Linux)
import RVIsolation
#endif

struct DoctorEnvironment {
    var home: HomeDirectory
    var pathEntries: [String]
    var fileManager: FileManager
    var launchAgentLoaded: Bool
    var leftovers: DoctorLeftoversView? = nil
    /// Install probes (launchd domains, trust manifest, owned files). Nil
    /// skips the install-problem checks entirely.
    var install: DoctorInstallProbes? = nil
    /// The box wall this machine gets. Nil where doctor does not probe it.
    var box: DoctorBoxView? = nil
    /// Running box helpers (`BoxHelperFix`). Nil where doctor does not probe.
    var boxHelpers: DoctorBoxHelpersView? = nil
    var vmsOn: [DoctorVMOn] = []
    /// Proves each wired agent through its own hook (`DoctorHookEntrypoints`).
    /// Nil skips proofs; `proofs` holds what it found once `collect` ran it.
    var prove: (@Sendable (HostAdapterInstallationSnapshot, OwnedPaths) async -> [HookProofResult])? = nil
    var proofs: [HookProofResult]? = nil
    /// Asks the agents rv's hook is in whether they run it. Nil asks
    /// nobody; `answers` holds what they said once `collect` asked.
    var askAgents: (@Sendable ([HookHost]) async -> AgentAnswers)? = nil
    var answers = AgentAnswers()
    /// Agents rv remembers wiring (`WiredAgentsRecord`).
    var wiredMemory: Set<HookHost> = []
    /// Hook miss notes from the last week (`HookMissNotes`). Nil skips
    /// rvd's speed section entirely.
    var missNotes: [HookMissNote]? = nil
    /// This user's rvd processes and socket. Nil where doctor did not look.
    var rvdInstances: DoctorRvdInstances? = nil
    /// The timed speed check, filled in by `DoctorRun.collect` when rvd answered.
    var speedTiming: DoctorSpeedTiming? = nil
    var now: Date = Date()
    /// The rest of doctor's checks (`DoctorMoreProbes`), given rvd's
    /// answer and whether the judge is on. Nil skips them.
    var more: ((ServiceDiagnosticResult, Bool) -> DoctorMoreFacts)? = nil
    /// The last 7 days of doctor history in one line (`DoctorHistoryRun`).
    var week: DoctorWeekSummary? = nil
    /// rvd's health log over the last day, when it was not quiet.
    var rvdHealth: String? = nil
    /// rvd's answer rate over the last week in one line (`RVDUptime`).
    var rvdUptime: String? = nil
    /// The week in `rvdUptime` was perfect (or had no calls).
    var rvdUptimePerfect: Bool = false
    /// `rv observe on` is in force (`observingAll(home:)`).
    var observingAll: Bool = false

    /// `person`: a person or a script ran `rv doctor`. rv's keeper passes
    /// false: it leaves the project folders alone, since macOS would ask the
    /// person about `~/Documents` out of nowhere, and prints no details.
    static func live(
        environment: [String: String] = CLIProcess.environment(), person: Bool = true
    ) -> DoctorEnvironment? {
        guard let home = HomeDirectory(validating: environment["HOME"] ?? "") else { return nil }
        let pathEntries = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let install = DoctorInstallProbes.live(
            home: home, pathEntries: pathEntries, xdgRuntimeDir: environment["XDG_RUNTIME_DIR"]
        )
        let leftovers = liveLeftovers()
        let unattached: Int
        if case .summary(let summary) = leftovers { unattached = summary.unattachedImageFiles } else { unattached = 0 }
        let paths = OwnedPaths(home: home)
        let health = RVDHealthLog.live(home: home.rawValue).read()
        let missNotes = HookMissNotes.read(
            url: HookMissNotes.url(configDirectory: URL(fileURLWithPath: paths.configDirectory)),
            now: Int64(Date().timeIntervalSince1970))
        let uptime = RVDUptime.make(events: health, misses: missNotes, now: Date())
        let observing = observingAll(home: home)
        let liveProve: @Sendable (HostAdapterInstallationSnapshot, OwnedPaths) async -> [HookProofResult] = { snapshot, paths in
            await DoctorHookEntrypoints.prove(snapshot, paths: paths, fileManager: .default)
        }
        let agents = AgentHookUse.live(home: home, environment: environment)
        let config = URL(fileURLWithPath: paths.configDirectory, isDirectory: true)
        let current = FileManager.default.currentDirectoryPath
        return DoctorEnvironment(
            home: home,
            pathEntries: pathEntries,
            fileManager: .default,
            launchAgentLoaded: install.launchd.map { $0.loadedInGui || $0.loadedInUser }
                ?? LaunchAgentProbe.isLoaded(label: SetupRun.launchAgentLabel),
            leftovers: leftovers,
            install: install,
            box: liveBox(),
            boxHelpers: BoxHelperFix.view(BoxHelperFix.scan(), home: home.rawValue, now: Date()),
            vmsOn: BoxHelperFix.vmsOn(home: home.rawValue),
            // The proof call keeps guarding under `rv observe on` (rvd, the
            // C hook and the wrappers check `rv_proof`), so it runs while
            // observing too; its stop stays out of the records.
            prove: liveProve,
            askAgents: { hosts in
                async let uses = BlockingIO.run { agents.uses(of: hosts) }
                guard person else { return await AgentAnswers(uses: uses) }
                async let folders = BlockingIO.run { agents.claudeFoldersWithoutHooks(current: current) }
                async let lastAsked = BlockingIO.run {
                    DecisionLog.isEnabled(inConfigDirectory: config)
                        ? DecisionLog(configDirectory: config).lastAsked(
                            by: Set(hosts), days: DoctorAsked.days, now: Date()) : nil
                }
                return await AgentAnswers(uses: uses, claudeFoldersOff: folders, lastAsked: lastAsked)
            },
            wiredMemory: WiredAgentsRecord(
                configDirectory: URL(fileURLWithPath: OwnedPaths(home: home).configDirectory, isDirectory: true)
            ).read(),
            missNotes: missNotes,
            rvdInstances: RvdInstanceProbe.live(home: home.rawValue).instances(),
            more: { diagnostics, judgeEnabled in
                DoctorMoreProbes.live(
                    paths: paths, pathEntries: pathEntries, install: install, diagnostics: diagnostics,
                    judgeEnabled: judgeEnabled, unattachedImageFiles: unattached)
            },
            week: DoctorHistoryRun.week(home: home, now: Int64(Date().timeIntervalSince1970)),
            rvdHealth: rvdHealthLine(health, now: Date()),
            rvdUptime: uptime.line,
            rvdUptimePerfect: uptime.missed == 0 && uptime.stalls == 0 && uptime.selfRestarts == 0
                && uptime.unexpectedExits == 0,
            observingAll: observing
        )
    }

    /// Whether `rv observe on` is in force, read the way rvd and the
    /// hooks read it (`observingSince`). Doctor uses it to read a proof
    /// that answered allow as an agent being watched; it decides nothing.
    static func observingAll(home: HomeDirectory) -> Bool {
        DoctorRun.observingSince(home: home) != nil
    }

    /// The last day of rvd's own health log in one line; nil when nothing
    /// suggests rvd was unavailable.
    static func rvdHealthLine(_ events: [RVDHealthEvent], now: Date) -> String? {
        let summary = RVDHealthSummary.make(events, since: now.addingTimeInterval(-86_400))
        return summary.isQuiet ? nil : summary.line
    }

    #if os(Linux)
    /// Which wall a box gets here (plan piece 8.11), in one line.
    static func liveBox() -> DoctorBoxView? {
        box(
            LinuxHostProbe.facts(.live()), open: LinuxBoxSupport.isOpen(.box),
            lighter: LinuxBoxSupport.isOpen(.cageFallback))
    }

    /// `open`: whether this rv opens boxes on Linux. `lighter`: whether it
    /// has the lighter box, which nobody gets without a yes (`BoxLighter`).
    static func box(_ facts: LinuxHostFacts, open: Bool, lighter: Bool) -> DoctorBoxView {
        let choice = LinuxWallChoice.choose(facts)
        guard open else {
            return DoctorBoxView(
                wall: choice.wallName, line: "rv box isn't on Linux yet · this machine: \(choice.doctorLine)")
        }
        guard let block = LinuxBoxBlock(facts) else { return DoctorBoxView(wall: choice.wallName, line: choice.doctorLine) }
        if lighter, case .success = LinuxWallChoice.cage(facts) {
            return DoctorBoxView(
                wall: choice.wallName, line: "a lighter box, when you say yes to it · no full box: \(block.reason)")
        }
        return DoctorBoxView(wall: "none", line: "no box can start here: \(block.reason)")
    }
    #else
    static func liveBox() -> DoctorBoxView? { nil }
    #endif

    #if os(macOS)
    /// The same read-only scans as `rv workspace leftovers`.
    struct LeftoversProbe {
        var sessions: () -> [DoctorUnfinishedRun] = {
            unfinished(
                WorkspaceHosts.leftovers(), home: CLIProcess.environment()["HOME"], now: Date())
        }
        /// Stranded images (nil when unknown), unattached image files, and
        /// the folders stranded images with no session record hide.
        var disk: () -> (Int?, Int, [String]) = {
            let disk = WorkspaceHosts.diskLeftovers()
            return (
                disk.attachedKnown ? disk.stranded.count : nil, disk.detachedImageFiles.count,
                disk.strandedMounts.compactMap(\.mountPoint).map(DisplayedText.field)
            )
        }
        /// The lifecycle log read (or there is none).
        var runsKnown: () -> Bool = { WorkspaceHosts.lifecycleLogReadable() }
        /// Project folders set aside for a box that is gone.
        var parked: () -> [DoctorParkedFolder] = {
            let home = CLIProcess.environment()["HOME"]
            guard let home else { return [] }
            return DoctorEnvironment.parked(WorkspaceHosts.parkedSavedFolders(home: home), home: home, now: Date())
        }
    }

    static func liveLeftovers(probe: LeftoversProbe = LeftoversProbe()) -> DoctorLeftoversView {
        let (stranded, unattached, hidden) = probe.disk()
        let runs = probe.sessions()
        var summary = DoctorLeftoversSummary(
            sessions: runs.count,
            strandedImages: stranded,
            unattachedImageFiles: unattached,
            hiddenFolders: hidden,
            unfinished: runs,
            parked: probe.parked()
        )
        summary.runsKnown = probe.runsKnown()
        return .summary(summary)
    }
    #else
    static func liveLeftovers() -> DoctorLeftoversView {
        guard LinuxBoxSupport.isOpen(.box) else { return .notApplicable }
        return leftovers(
            WorkspaceHosts.leftovers(), copies: WorkspaceCommandRun.unlandedCopies(),
            runsKnown: WorkspaceHosts.lifecycleLogReadable(), home: CLIProcess.environment()["HOME"], now: Date())
    }

    /// As `rv workspace leftovers` lists them on Linux, where a box is no
    /// disk image but a copy in rv's folder. A copy rv has not kept yet goes
    /// with its run that never finished.
    static func leftovers(
        _ runs: [WorkspaceLeftover], copies: [ProjectCopyLeft], runsKnown: Bool, home: String?, now: Date
    ) -> DoctorLeftoversView {
        let projects = Set(runs.map(\.project))
        let runs = unfinished(runs, home: home, now: now)
        var summary = DoctorLeftoversSummary(
            sessions: runs.count, strandedImages: 0, unattachedImageFiles: 0, unfinished: runs,
            copies: copies.filter { $0.isKept || $0.project.map(projects.contains) != true }.map { copy in
                DoctorKeptCopy(path: shown(copy.path, home: home), place: copy.project.map { BoxHelperFix.place($0, home: home) })
            })
        summary.runsKnown = runsKnown
        return .summary(summary)
    }
    #endif

    /// Each run the lifecycle log never closed, by its folder: `ncba_demo`,
    /// `~/ncba_demo`, the day it last moved, and whether recovery is blocked.
    static func unfinished(
        _ leftovers: [WorkspaceLeftover], home: String?, now: Date, calendar: Calendar = .current
    ) -> [DoctorUnfinishedRun] {
        leftovers.map { leftover in
            let place = BoxHelperFix.place(leftover.project, home: home)
            var blocked = false
            if case .blocked = leftover.attachment { blocked = true }
            return DoctorUnfinishedRun(
                place: place, path: shown(leftover.project, home: home),
                since: BoxHelperFix.day(leftover.recordedAt, now: now, calendar: calendar), blocked: blocked)
        }
    }

    /// `path` as a command takes it: `~/ncba_demo`.
    private static func shown(_ path: String, home: String?) -> String {
        let place = BoxHelperFix.place(path, home: home)
        let inHome = place != DisplayedText.field(path) && place != "~"
        return inHome ? "~/" + place : DisplayedText.field(path)
    }

    /// Each parked folder as a command takes it (`~/.rv-saved-2E52…`),
    /// with the day it last changed when that is not today.
    static func parked(
        _ folders: [ParkedSavedFolder], home: String?, now: Date, calendar: Calendar = .current
    ) -> [DoctorParkedFolder] {
        folders.map { folder in
            DoctorParkedFolder(
                path: shown(folder.path, home: home),
                since: folder.modified.flatMap { BoxHelperFix.day($0, now: now, calendar: calendar) },
                was: folder.original.map { shown($0, home: home) },
                putBack: folder.originalFree
                    ? folder.original.map { DoctorPutBack(saved: folder.path, original: $0) } : nil,
                guessed: folder.guessed)
        }
    }
}

struct DoctorOutcome: Equatable, Sendable {
    var stdout: String
    var stderr: String
    var exitCode: Int32
    /// What doctor can fix by itself after one yes at a terminal; nil for
    /// robot output, a healthy run, or nothing it can fix.
    var repair: DoctorRepairPlan? = nil
    /// The helper scan ran and found no stale box helper.
    var boxHelpersClean: Bool = false
    /// What doctor found, for the keeper and doctor history.
    var model: DoctorViewModel? = nil
}

enum DoctorRun {
    /// One `rv doctor`: rvd's snapshot is asked for while the local probes
    /// (host files, launchd, trust, leftovers) run, so the slower of the two
    /// sets the time, not their sum. A healthy rvd's snapshot also spares
    /// the in-process pack compile (`ServiceClient.diagnostics`). Nil when
    /// there is no HOME to inspect.
    static func collect(
        environment: () -> DoctorEnvironment?,
        client: ServiceClient,
        appearance: CLIAppearance,
        details: Bool = true,
        clock: () -> Date = Date.init,
        speed: (ServiceClient) async -> DoctorSpeedTiming = { await DoctorSpeedCheck.live(client: $0) }
    ) async -> DoctorOutcome? {
        let started = clock()
        async let diagnostics = client.diagnostics()
        guard var environment = environment() else {
            _ = await diagnostics
            return nil
        }
        // Proof calls run beside rvd's snapshot, every agent at once, and so
        // does asking the agents themselves.
        let paths = OwnedPaths(home: environment.home)
        if let snapshot = try? HostAdapterInstallation.inspect(
            paths: paths, pathEntries: environment.pathEntries, fileManager: environment.fileManager) {
            let (prove, askAgents) = (environment.prove, environment.askAgents)
            let hosts = HookHost.setupSlotOrder.filter { [.wired, .occupied].contains(snapshot.state(for: $0)) }
            async let answers = askAgents?(hosts)
            environment.proofs = await prove?(snapshot, paths)
            environment.answers = await answers ?? AgentAnswers()
        }
        let result = await diagnostics
        // Timed only once rvd answered: 20 hook-shaped calls, well under
        // 0.3 s on a healthy rvd, bounded at a few seconds on a sick one.
        if case .xpc = result, environment.missNotes != nil {
            environment.speedTiming = await speed(client)
        }
        return run(
            environment: environment, diagnostics: result, appearance: appearance,
            details: details, seconds: clock().timeIntervalSince(started))
    }

    static func run(
        environment: DoctorEnvironment,
        diagnostics: ServiceDiagnosticResult,
        appearance: CLIAppearance,
        details: Bool = true,
        seconds: Double? = nil
    ) -> DoctorOutcome {
        let model: DoctorViewModel
        do {
            model = try inspect(environment: environment, diagnostics: diagnostics)
        } catch {
            return DoctorOutcome(
                stdout: "",
                stderr: CLIErrorLine.text("rv doctor could not inspect the host adapters"),
                exitCode: 1
            )
        }
        let stdout: String
        switch appearance {
        case .robot:
            do {
                stdout = try robotText(model) + "\n"
            } catch {
                // Defensive (see RobotDocument.jsonString): render cannot
                // fail on plain payloads, so this arm is untestable by seam.
                // The detail is interpolated so a future real encoding
                // failure stays diagnosable from stderr.
                return DoctorOutcome(
                    stdout: "",
                    stderr: CLIErrorLine.text("rv doctor could not render its JSON (\(error))"),
                    exitCode: 1
                )
            }
        case .pretty(let palette):
            // rv ink: the glance by default, every fact with --details.
            let lines = details
                ? DoctorRenderer().render(model, palette: palette)
                : DoctorGlanceRenderer(
                    machine: Self.machine, seconds: palette.colorsEnabled ? seconds : nil,
                    version: "\(CommandVocabulary.program) \(ProductVersion.semver)"
                ).render(model, palette: palette)
            stdout = PrettyWriter.join(lines)
        }
        var repair: DoctorRepairPlan?
        if case .pretty = appearance { repair = DoctorRepairPlan.plan(model) }
        var clean = false
        if case .checked = model.boxHelpers, model.boxHelpers?.stale.isEmpty == true { clean = true }
        return DoctorOutcome(
            stdout: stdout,
            stderr: "",
            exitCode: model.isHealthy ? 0 : 1,
            repair: repair,
            boxHelpersClean: clean,
            model: model
        )
    }

    /// The oldest macOS the micro-VM runs on.
    static var minimumMacOS: Int {
        #if os(macOS) || os(Linux)
        BoxAgentPreflight.minimumMacOS
        #else
        26
        #endif
    }

    /// `this Mac` or `this machine`, as the verdict names it.
    static var machine: String {
        #if os(macOS)
        "this Mac"
        #else
        "this machine"
        #endif
    }

    private static func inspect(
        environment: DoctorEnvironment,
        diagnostics: ServiceDiagnosticResult
    ) throws -> DoctorViewModel {
        let paths = OwnedPaths(home: environment.home)
        let snapshot = OperatorSnapshot.project(
            OperatorInputs(
                diagnostics: diagnostics,
                launchAgent: .observed(
                    ServiceHealth.launchAgentState(
                        installed: environment.fileManager.fileExists(atPath: paths.evaluateServiceFile),
                        loaded: environment.launchAgentLoaded
                    )
                ),
                packs: homePacks(home: environment.home),
                hosts: try HostAdapterInstallation.inspect(
                    paths: paths,
                    pathEntries: environment.pathEntries,
                    fileManager: environment.fileManager
                )
            )
        )
        var service = snapshot.health.service
        service.fix = serviceFix(snapshot.health, paths: paths)
        service.trust = environment.install?.daemonTrust
        let guardConfig = GuardConfig.read(
            configDirectory: URL(fileURLWithPath: paths.configDirectory, isDirectory: true))
        var model = DoctorViewModel(
            service: service,
            packs: packsView(
                snapshot.packs,
                packCheckReady: snapshot.health.packCheckReady
            ),
            hosts: HookHost.setupSlotOrder.map { host in
                let installation = snapshot.hosts.installation(for: host)
                return DoctorHostView(
                    host: host,
                    state: doctorHostState(installation),
                    fileTools: snapshot.hosts.fileTools(for: host)
                )
            },
            config: configState(path: paths.configDirectory, fileManager: environment.fileManager),
            safety: ManagedGate.effectiveSafety(
                home: environment.home,
                workspace: URL(
                    fileURLWithPath: environment.fileManager.currentDirectoryPath,
                    isDirectory: true
                )
            ),
            blocksEnabled: DenialLedgerPreferences.isEnabled(
                inConfigDirectory: URL(fileURLWithPath: paths.configDirectory, isDirectory: true)
            ),
            judgeEnabled: guardConfig.judgeRuns,
            judgeLive: guardConfig.judgeDecides,
            leftovers: environment.leftovers,
            problems: (environment.install.map {
                DoctorInstallChecks.problems(paths: paths, fileManager: environment.fileManager, probes: $0)
                    + DoctorInstallChecks.adapterRuntime(
                        hosts: snapshot.hosts, paths: paths, fileManager: environment.fileManager, probes: $0)
                    + [DoctorInstallChecks.systemdUserManager(
                        $0.systemdUserManagerReachable, health: snapshot.health, paths: paths)].compactMap { $0 }
            } ?? []) + judgeProblems(environment: environment, diagnostics: diagnostics, paths: paths)
                + packsConfigProblems(home: environment.home)
                + [agentWatchProblem(paths: paths, fileManager: environment.fileManager)].compactMap { $0 }
        )
        model.box = environment.box
        model.boxHelpers = environment.boxHelpers
        model.vmsOn = environment.vmsOn
        model.proofs = environment.proofs.map { proofs in
            proofs.map { proof in
                // The hook works and the agent never calls it.
                guard case .off? = environment.answers.uses[proof.host],
                      proof.isProved || (environment.observingAll && proof.outcome == .answeredAllow)
                else { return proof }
                return HookProofResult(host: proof.host, outcome: .notAsked, milliseconds: proof.milliseconds)
            }
        }
        model.asked = environment.answers.lastAsked.map { asked in
            asked.mapValues { DoctorAsked(at: $0, words: SetupScreenWords.when($0, now: environment.now)) }
        }
        model.lostHooks = HookHost.setupSlotOrder.filter {
            environment.wiredMemory.contains($0) && snapshot.hosts.installation(for: $0).state == .missing
        }
        model.strippedHooks = model.hosts
            .filter { [.absentFile, .broken].contains($0.state) && environment.wiredMemory.contains($0.host) }
            .map(\.host)
        if let notes = environment.missNotes {
            model.speed = DoctorSpeedCheck.view(
                timing: environment.speedTiming, notes: notes, instances: environment.rvdInstances,
                now: environment.now, observingSince: observingSince(home: environment.home))
        }
        if let more = environment.more {
            let facts = more(diagnostics, model.judgeEnabled)
            model.checks = DoctorMoreChecks.checks(facts, paths: paths, minimumMacOS: minimumMacOS)
            if let image = facts.agentImage, image.ready == true { model.agentImageReady = "agent image \(image.version)" }
            let superseded = model.checks.reduce(into: Set<String>()) { $0.formUnion($1.supersedes) }
            model.problems.removeAll { superseded.contains($0.id) }
        }
        model.checks = hookUseChecks(environment, hosts: snapshot.hosts) + model.checks
        model.week = environment.week
        model.rvdHealth = environment.rvdHealth
        model.rvdUptime = environment.rvdUptime
        model.rvdUptimePerfect = environment.rvdUptimePerfect
        model.observingAll = environment.observingAll
        let config = GuardConfig.read(home: environment.home)
        model.modeWord = observingSince(home: environment.home) != nil
            ? observingWord
            : modeWord(
                GuardModeResolution.resolve(config, host: nil, environment: ProcessInfo.processInfo.environment, now: Date()),
                paused: config.activePause(at: Date()) != nil)
        return model
    }

    /// What the agents themselves say about rv's hook, as findings. A hook
    /// slot rv can't read counts only when the agent refuses the file too:
    /// anything else there is another tool's hook.
    private static func hookUseChecks(
        _ environment: DoctorEnvironment, hosts: HostAdapterInstallationSnapshot
    ) -> [DoctorMoreCheck] {
        var checks = HookHost.setupSlotOrder.compactMap { host -> DoctorMoreCheck? in
            let wired = hosts.state(for: host) == .wired
            switch environment.answers.uses[host] {
            case .off(.refused(let file, let why))?: return .hookOff(host, .refused(file: file, why: why))
            case .off(let off)? where wired: return .hookOff(host, off)
            case .noAnswer? where wired: return .hookUnknown(host)
            case .on?, .off?, .noAnswer?, .cannotAsk?, nil: return nil
            }
        }
        if hosts.state(for: .claude) == .wired, checks.contains(where: { $0.id == DoctorMoreCheck.hookOffID(.claude) }) == false,
           let folders = DoctorMoreCheck.hookOffFolders(environment.answers.claudeFoldersOff) {
            checks.append(folders)
        }
        return checks
    }

    /// `rv observe on`, read the way rvd and the hooks read it.
    static let observingWord = "observing (rv observe off stops it)"

    /// When `rv observe on` started (distant past when the switch has no
    /// start time), or nil when rv is not observing.
    static func observingSince(home: HomeDirectory) -> Date? {
        guard ObservingState.current(home: home).everything,
              let config = ObserveAllSwitch.config(
                  configFile: ObserveAllSwitch.configFile(home: home),
                  managedDirectory: ManagedPolicyLocation.installedDirectory)
        else { return nil }
        return config.observeSince ?? .distantPast
    }

    /// rv's one posture, `guarding`. Watch mode is gone (0.4.0): the owner's
    /// `rv pause` reads `paused`, and a watch mode still stored from before
    /// says it is not guarding and what moves it.
    static let notGuarding = "not guarding (rv setup fixes it)"

    static func modeWord(_ mode: GuardMode, paused: Bool = false) -> String {
        switch mode {
        case .enforce: CommandVocabulary.PlannedWord.guarding
        case .observe: paused ? "paused" : notGuarding
        }
    }

    /// Why the agent watch's last quiet run (`rv setup --background`) could
    /// not act: it prints nothing itself and leaves the reason for here.
    static func agentWatchProblem(paths: OwnedPaths, fileManager: FileManager) -> DoctorProblem? {
        AgentWatch.Note.read(layout: paths, files: FileOps(fileManager: fileManager))?.problem.map {
            DoctorProblem(
                id: "agent-watch", severity: .warn, summary: DisplayedText.field($0),
                fix: CommandVocabulary.Command.setup.invocation)
        }
    }

    /// The judge rows: why the pool agent is not running, a manifest that
    /// verifies no supervisor, a config or cache dir another account can
    /// write, and rvd's own judge warnings.
    private static func judgeProblems(
        environment: DoctorEnvironment,
        diagnostics: ServiceDiagnosticResult,
        paths: OwnedPaths
    ) -> [DoctorProblem] {
        let install: [DoctorProblem] = environment.install.map { probes in
            [
                DoctorJudgeChecks.agent(
                    paths: paths, fileManager: environment.fileManager,
                    loaded: probes.judgeLoaded, bundleInstalled: probes.judgeBundleInstalled,
                    loadedInBothDomains: probes.judgeLoadedInBothDomains),
                DoctorJudgeChecks.manifestRole(
                    lacksJudge: DoctorJudgeChecks.lacksJudge(paths: paths, manifestRoles: probes.manifestRoles)),
            ].compactMap { $0 }
        } ?? []
        return install
            + [DoctorJudgeChecks.cacheExposure(configDirectory: paths.configDirectory)].compactMap { $0 }
            + DoctorJudgeChecks.serviceWarnings(diagnostics)
    }

    /// One-line repair for a service that is not running cleanly. Hooks have
    /// no in-process fallback, so every non-running state needs one.
    /// `rv service restart` drives launchd on macOS and systemctl --user on
    /// Linux, or starts rvd directly where no systemd user manager runs.
    static let restartCommand = "rv service restart"

    static func serviceFix(_ health: ServiceHealth, paths: OwnedPaths) -> String? {
        let setup = "run \(paths.localRv) setup"
        let restart = restartCommand
        switch health {
        case .reachable:
            return nil
        case .notInstalled:
            return setup
        case .requestFailed(.daemonRejected, _):
            return "\(setup), then \(restart)"
        case .down, .requestFailed:
            return "\(restart); if it stays down, \(setup)"
        case .skew:
            return "\(restart) (loads the installed rvd); if it persists, reinstall rv"
        }
    }

    /// HOME config is the pack enablement source. A failed read is a broken
    /// registry — never invent IDs from a reachable rvd snapshot.
    static func packsView(
        _ packs: OperatorPacks,
        packCheckReady: Bool
    ) -> DoctorPacksView {
        switch packs {
        case .home(let ids):
            DoctorPacksView(
                enabled: ids,
                registry: packCheckReady ? .ready : .broken
            )
        case .unreadable:
            DoctorPacksView(enabled: [], registry: .broken)
        }
    }

    /// Each `[packs]` line rv does not read, by file and line: a misspelt
    /// key or entry, or a pack id a bundle update dropped (G6b). The doors
    /// skip such a line, so the pack it names is not enforced; the owner
    /// is told where. An unreadable file is the broken pack registry row.
    static func packsConfigProblems(home: HomeDirectory) -> [DoctorProblem] {
        guard let problems = try? PacksFacade.configProblems(home: home) else { return [] }
        let file = DisplayedText.field(PacksConfigStore.configURL(home: home).path)
        return problems.map { problem in
            let location = problem.line.map { "\(file):\($0)" } ?? file
            return DoctorProblem(
                id: "packs-config", severity: .warn,
                summary: "\(location)  [packs] \(problem.problem); rv skips this line", fix: problem.fix)
        }
    }

    private static func homePacks(home: HomeDirectory) -> OperatorPacks {
        do {
            // The doors fail closed to every pack on an unreadable config;
            // doctor must report that instead of a healthy registry.
            _ = try PacksConfigStore.load(home: home)
            return .home(try PacksFacade.effectiveIDs(home: home))
        } catch {
            return .unreadable
        }
    }

    /// Doctor consumes inspect state. Miss-path `.wired` already required sibling `rv-cli`.
    private static func doctorHostState(_ installation: HostAdapterInstallation) -> DoctorHostState {
        installation.state
    }

    private static func configState(
        path: String,
        fileManager: FileManager
    ) -> DoctorConfigState {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory) else {
            return .readable
        }
        guard isDirectory.boolValue, fileManager.isReadableFile(atPath: path) else {
            return .unreadable
        }
        return .readable
    }

    private static func robotText(_ model: DoctorViewModel) throws -> String {
        try RobotDocument.doctor(doctorRobotPayload(from: model)).render()
    }
}

extension ServiceHealth {
    var service: DoctorServiceView {
        switch self {
        case .reachable(let facts):
            xpcService(state: .running, facts: facts)
        case .down(let source):
            serviceView(state: .down, source: source, localWarning: nil)
        case .notInstalled(let local):
            localService(state: .notInstalled, local: local, warning: nil)
        case .skew(let reason, let source):
            serviceView(state: .skew, source: source, localWarning: reason?.statusMessage)
        case .requestFailed(let failure, let local):
            localService(state: .down, local: local, warning: failure.statusMessage)
        }
    }

    private func serviceView(
        state: DoctorServiceState,
        source: Source,
        localWarning: String?
    ) -> DoctorServiceView {
        switch source {
        case .xpc(let facts):
            // XPC snapshots have no typed skew reason; keep the generic lastError warning.
            xpcService(state: state, facts: facts)
        case .local(let local):
            localService(state: state, local: local, warning: localWarning)
        }
    }

    private func xpcService(
        state: DoctorServiceState,
        facts: Reachable
    ) -> DoctorServiceView {
        DoctorServiceView(
            state: state,
            protocolName: facts.snapshot.protocolName,
            serviceSemver: facts.snapshot.serviceSemver,
            label: facts.snapshot.label,
            fallback: facts.localCorePacksReady ? .ready : .unavailable,
            launchAgent: facts.launchAgent,
            warning: facts.snapshot.lastError == nil ? nil : "service reported an error"
        )
    }

    private func localService(
        state: DoctorServiceState,
        local: Local,
        warning: String?
    ) -> DoctorServiceView {
        DoctorServiceView(
            state: state,
            protocolName: ProtocolVersion.name,
            serviceSemver: local.serviceSemver,
            label: SetupRun.launchAgentLabel,
            fallback: local.corePacksReady ? .ready : .unavailable,
            launchAgent: local.launchAgent,
            warning: warning
        )
    }
}
