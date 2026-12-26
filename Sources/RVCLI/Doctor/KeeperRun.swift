#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVPolicy
import RVPresentation
import RVService
#if os(macOS) || os(Linux)
import RVIsolation
#endif

/// The keeper's single-instance lock: `flock` on `keeper.lock` in rv's
/// config dir, never through a link. A second keeper finds it held and
/// exits.
struct KeeperLock {
    static let fileName = "keeper.lock"
    let fd: Int32

    /// The lock, or nil when another keeper holds it or the file isn't a
    /// regular file this user owns.
    static func acquire(configDirectory: URL) -> KeeperLock? {
        let path = configDirectory.appendingPathComponent(fileName).path
        let fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              flock(fd, LOCK_EX | LOCK_NB) == 0
        else {
            close(fd)
            return nil
        }
        return KeeperLock(fd: fd)
    }

    func release() {
        _ = flock(fd, LOCK_UN)
        close(fd)
    }
}

/// The seams the keeper heals through; `live` is rv's own code for each.
struct KeeperActions {
    var restartRvd: () async -> KeeperOutcome
    var speed: (DoctorSpeedRepair) async -> KeeperOutcome
    var rewire: (HookHost) async -> KeeperOutcome
    var stopHelpers: ([DoctorBoxHelper]) -> KeeperOutcome
    var restartJudge: () -> KeeperOutcome
    var detachVolume: (String) -> KeeperOutcome
    var stopVMs: ([DoctorVMOn]) -> KeeperOutcome = { _ in .skipped }
    var clearTestLeftovers: () -> KeeperOutcome = { .skipped }
}

/// `rv doctor --heal`: run doctor's checks, apply only the heals, write
/// history, and tell the person once when something needs them.
enum KeeperRun {
    /// A run's soft bound; a heal needs `perHeal` left to start.
    static let budget: Duration = .seconds(20)
    static let perHeal: Duration = .seconds(4)
    /// The hard bound: SIGALRM ends a keeper that overran.
    static let hardStopSeconds: UInt32 = 45

    /// Runs each heal in order while the budget lasts. A heal past the
    /// budget is skipped, to run next time.
    static func apply(
        _ items: [KeeperItem], actions: KeeperActions, timeLeft: () -> Duration
    ) async -> [(KeeperItem, KeeperOutcome?)] {
        var results: [(KeeperItem, KeeperOutcome?)] = []
        for item in items {
            guard let heal = item.heal else {
                results.append((item, nil))
                continue
            }
            guard timeLeft() >= perHeal else {
                results.append((item, .skipped))
                continue
            }
            let outcome: KeeperOutcome
            switch heal {
            case .restartRvd: outcome = await actions.restartRvd()
            case .speed(let repair): outcome = await actions.speed(repair)
            case .rewireHook(let host): outcome = await actions.rewire(host)
            case .stopHelpers(let helpers): outcome = actions.stopHelpers(helpers)
            case .restartJudge: outcome = actions.restartJudge()
            case .detachVolume(let device): outcome = actions.detachVolume(device)
            case .stopVMs(let vms): outcome = actions.stopVMs(vms)
            case .clearTestLeftovers: outcome = actions.clearTestLeftovers()
            }
            results.append((item, outcome))
        }
        return results
    }

    /// The whole run; the process's exit code.
    static func run(environment: [String: String] = CLIProcess.environment()) async -> Int32 {
        // Guardrail 8: an agent gets doctor's report, never its fixes.
        guard AgentHostMarkers.underAnAgent(in: environment) == false else {
            CommandContext.writeStderr(CLIErrorLine.text("rv doctor --heal runs from rv's keeper, never inside an agent"))
            return 2
        }
        alarm(hardStopSeconds)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: budget)
        guard let home = HomeDirectory(validating: environment["HOME"] ?? "") else { return 0 }
        let config = DoctorHistoryRun.configDirectory(home: home)
        guard let lock = KeeperLock.acquire(configDirectory: config) else { return 0 }
        defer { lock.release() }
        let client = ServiceClient.probing(home: home)
        guard let outcome = await DoctorRun.collect(
            environment: { DoctorEnvironment.live(environment: environment, person: false) }, client: client,
            appearance: .robot, details: false),
            let model = outcome.model
        else { return 0 }
        let context = KeeperContext.live(home: home)
        let left = leftBehind(home: home)
        let items = KeeperPlan.items(
            model, remembered: context.remembered, offHosts: context.offHosts, stranded: left.volumes,
            testLeftovers: left.tests)
        let results = await apply(
            items, actions: live(home: home, client: client), timeLeft: { clock.now.duration(to: deadline) })
        let now = Int64(Date().timeIntervalSince1970)
        let history = DoctorHistoryLog.read(url: DoctorHistoryLog.url(configDirectory: config), now: now)
        let events = KeeperHistory.events(results, history: history, now: now, sameDay: sameLocalDay)
        DoctorHistoryRun.record(events, home: home, now: now)
        let asks = events.filter { $0.kind == .needsYou }
        if asks.isEmpty == false { KeeperNotifier.live.post(KeeperNotifier.message(asks)) }
        for event in events {
            CommandContext.writeStdout("\(event.kind.rawValue) \(event.check)\n")
        }
        return 0
    }

    static func sameLocalDay(_ a: Int64, _ b: Int64) -> Bool {
        Calendar.current.isDate(
            Date(timeIntervalSince1970: TimeInterval(a)), inSameDayAs: Date(timeIntervalSince1970: TimeInterval(b)))
    }

    /// How long rv's own test leftovers stay before the keeper clears them.
    static let testLeftoverAge: TimeInterval = 3_600

    /// Box volumes mounted with no box, and how many folders rv's own tests
    /// left; a test's volume counts only as the second (macOS).
    static func leftBehind(home: HomeDirectory) -> (volumes: [KeeperStrandedVolume], tests: Int) {
        #if os(macOS)
        let stranded = BoxRun.strandedMounts()
        let volumes = stranded.filter { BoxOwnTestFolder($0.folder) == nil }.map {
            KeeperStrandedVolume(device: $0.device, restoresOnStart: $0.restoresOnStart)
        }
        let tests = testLeftovers(home: home, stranded: stranded)
        return (volumes, Set(tests.boxes.map(\.project) + tests.mounts.map(\.folder)).count)
        #else
        return ([], 0)
        #endif
    }

    #if os(macOS)
    /// What no test can still be using: its folder untouched for an hour.
    private static func testLeftovers(
        home: HomeDirectory, stranded: [StrandedBoxMount]
    ) -> (boxes: [BoxListing], mounts: [StrandedBoxMount]) {
        let now = Date()
        let rows = BoxRows.rows(BoxRun.listings(home: home, memory: false), stranded: stranded, now: now)
        guard case .leftovers(let boxes, let mounts)? = rows.last else { return ([], []) }
        func isOld(_ folder: String) -> Bool {
            guard let root = BoxOwnTestFolder(folder)?.root else { return false }
            var info = stat()
            guard lstat(root, &info) == 0 else { return false }
            return now.timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) > testLeftoverAge
        }
        // A few each hour: the run has `hardStopSeconds` for everything.
        return (Array(boxes.filter { isOld($0.project) && now.timeIntervalSince($0.lastActive) > testLeftoverAge }.prefix(4)),
                Array(mounts.filter { isOld($0.folder) }.prefix(4)))
    }
    #endif

    // MARK: - Live heals

    static func live(home: HomeDirectory, client: ServiceClient) -> KeeperActions {
        let speedFix = DoctorSpeedFix.live(home: home.rawValue, client: client)
        return KeeperActions(
            restartRvd: {
                if let why = speedFix.restart() { return .failed("restart failed: " + why) }
                let answers = await client.verifyHookService(attempts: 3, retryDelayNanoseconds: 500_000_000)
                return answers ? .healed : .failed("it didn't answer after a restart")
            },
            speed: { repair in
                if case .cleanup(let stop, let socket) = repair,
                   speedFix.instances.cleanup(stop: stop, socket: socket).left.isEmpty == false {
                    return .failed("an extra rvd is still running")
                }
                if let why = speedFix.restart() { return .failed("restart failed: " + why) }
                let timing = await speedFix.retime()
                return timing.isSlow ? .failed("still slow after a restart") : .healed
            },
            rewire: { host in await rewireAndProve(host, home: home) },
            stopHelpers: { helpers in
                #if os(macOS)
                let report = BoxHelperProbe.stopper().stop(helpers.map(\.facts))
                return report.allGone ? .healed : .failed("a helper is still running")
                #else
                return .skipped
                #endif
            },
            restartJudge: { DoctorCheckFix.restartJudge() ? .healed : .failed("the pool didn't restart") },
            detachVolume: { device in
                #if os(macOS)
                return BoxTidyRun.detach(device) ? .healed : .failed("it is still in use")
                #else
                return .skipped
                #endif
            },
            stopVMs: { vms in
                #if os(macOS)
                let left = vms.filter { BoxHelperProbe.stopHold(pid: $0.pid, workspace: $0.workspace) == false }
                return left.isEmpty ? .healed : .failed("a box VM is still on")
                #else
                return .skipped
                #endif
            },
            clearTestLeftovers: {
                #if os(macOS)
                let left = testLeftovers(home: home, stranded: BoxRun.strandedMounts())
                let outcome = BoxCloseRun.clear(
                    left.boxes, left.mounts, now: Date(), configDirectory: DoctorHistoryRun.configDirectory(home: home))
                // One a test still uses is not the person's to fix: the
                // next run tries again.
                if case .tidied = outcome { return .healed }
                return .skipped
                #else
                return .skipped
                #endif
            })
    }

    /// `rv setup`'s own write for one agent (as `rv host mode` re-wires a
    /// host), never over another tool's hook (`force: false`), then the
    /// proof call through the hook it wrote.
    static func rewireAndProve(_ host: HookHost, home: HomeDirectory) async -> KeeperOutcome {
        guard let env = SetupEnvironment.live() else { return .skipped }
        let layout = OwnedPaths(home: env.home)
        let files = FileOps(fileManager: env.fileManager)
        guard let snapshot = try? SetupRun.inspectInstallations(layout: layout, env: env) else {
            return .failed("rv couldn't read its settings")
        }
        let lifted = snapshot.rewiring(
            remembered: KeeperContext.live(home: home).remembered,
            exists: { files.fileExists($0) || files.isSymbolicLink($0) })
        let installation = lifted.installation(for: host)
        switch installation.state {
        case .absentFile, .broken: break
        // Not found where rv looks from here (a launchd PATH), or already
        // back: nothing to heal and nothing to say.
        case .missing, .wired: return .skipped
        case .occupied: return .failed("another tool holds the slot now")
        }
        if let interpreter = AdapterRuntime.interpreter(for: host), env.resolveInterpreter(interpreter) == nil {
            return .failed("\(interpreter) doesn't run")
        }
        guard case .write(let write) = SetupWorkPlanBuilder.step(
            for: host, installation: installation, layout: layout, force: false)
        else { return .failed("rv couldn't put it back") }
        guard case .wired = try? HostLifecycle.perform(write, env: env, layout: layout, files: files) else {
            return .failed("rv couldn't put it back")
        }
        guard let after = try? SetupRun.inspectInstallations(layout: layout, env: env) else {
            return .failed("rv couldn't read it back")
        }
        let proofs = await DoctorHookEntrypoints.prove(after, paths: layout, fileManager: env.fileManager)
        HookProofTimes(configDirectory: URL(fileURLWithPath: layout.configDirectory, isDirectory: true)).record(proofs)
        guard proofs.first(where: { $0.host == host })?.isProved == true else {
            return .failed("put back, but it didn't pass the proof")
        }
        if case .off? = env.hookUse([host])[host] {
            return .failed("put back, but \(HookOffWords.what(host))")
        }
        return .healed
    }
}

/// What the keeper's plan needs besides doctor's model.
struct KeeperContext: Equatable {
    var remembered: Set<HookHost>
    var offHosts: Set<HookHost>

    /// rv's wired-agent memory and the agents turned off (an organization
    /// gate keeps every agent on, as setup does).
    static func live(home: HomeDirectory) -> KeeperContext {
        let config = DoctorHistoryRun.configDirectory(home: home)
        var off: Set<HookHost> = []
        if ManagedGate.pinsEnforce(home: home) == false,
           case .entries(let entries) = HostModeStore(configDirectory: config).read() {
            off = Set(entries.filter { $0.value == .off }.keys)
        }
        return KeeperContext(remembered: WiredAgentsRecord(configDirectory: config).read(), offHosts: off)
    }
}

/// One macOS notification when the keeper finds something only the person
/// can fix. Never for a heal; at most once per problem per day (the
/// history's `needs-you` de-dup decides what is new).
struct KeeperNotifier {
    var post: (String) -> Void

    /// `rv needs you: Boxes can't open. Run rv doctor.`
    static func message(_ asks: [DoctorHistoryEvent]) -> String {
        guard let first = asks.first else { return "" }
        let what = asks.count == 1 ? first.head : "\(asks.count) things"
        return "rv needs you: \(what). Run rv doctor."
    }

    /// An AppleScript string literal's body: `\` and `"` escaped, control
    /// characters turned to spaces, at most 200 characters.
    static func escaped(_ text: String) -> String {
        var out = ""
        for character in text.prefix(200) {
            switch character {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            default:
                let control = character.unicodeScalars.contains { $0.properties.generalCategory == .control }
                    || character.isNewline
                out += control ? " " : String(character)
            }
        }
        return out
    }

    /// `display notification "…" with title "rv"`.
    static func script(_ message: String) -> String {
        "display notification \"\(escaped(message))\" with title \"rv\""
    }

    static var live: KeeperNotifier {
        KeeperNotifier { message in
        #if os(macOS)
        // Unverified on macOS in this change: osascript, argv only, bounded.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script(message)]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return }
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning, Date() < deadline { usleep(50_000) }
        if process.isRunning { process.terminate() }
        #endif
        }
    }
}
