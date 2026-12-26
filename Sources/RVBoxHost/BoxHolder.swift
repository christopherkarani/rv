#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVMicroVMCore
import Synchronization

/// The process that holds one project's warm VM (plan piece 1.6).
///
/// `rv-microvm run --box-*` starts it on first use (`rv-microvm hold`, its
/// own session, outliving the run) and talks to it over a private unix
/// socket (``BoxHolderPaths``). Every agent in the project runs in this one
/// VM. The VM boots on the first agent and is shared by the agents that
/// join while it runs; when the last session ends the project tree is left
/// for rv to bring home and the VM stops, and the holder exits with it
/// (19 Dec 2026: nothing of a box stays on after its last agent; it used to
/// linger warm, then asleep for a day, holding its memory). While every
/// agent waits on the person and the guest is quiet the VM rests (paused,
/// ``BoxRest``) and the first key wakes it. A run that
/// brings other ports joins a busy VM on a spare relay lane
/// (``BoxSeatLanes``). The disks persist. SIGTERM (`rv box done` ending a
/// box with an agent stepped away) ends every agent the normal way, its
/// work exported first, then stops.
///
/// The run keeps the owner's terminal: input, output, size and signals
/// travel as ``BoxAttachFrame``s, so this process never holds a descriptor
/// of the terminal. A run that vanishes ends its guest command; only the
/// detach keys leave one running.
actor BoxHolder {
    let options: BoxHoldOptions
    private let boot: BoxBoot
    var core = BoxWarmHolder()
    var machine: (any BoxGuestMachine)?
    var booting: Task<any BoxGuestMachine, Error>?
    /// The one VM on this box's disks: a boot waits for the last to end.
    private var slot = BoxVMSlot()
    /// The run last told to boot. It boots though it left meanwhile when
    /// another run joined on that boot.
    private var bootsFor: Int?
    var sessions: [Int: BoxSession] = [:]
    private var owners: [ObjectIdentifier: Int] = [:]
    /// Joining sessions' seats: worktree, branch, home, and the guest relay
    /// of the lane they took.
    private var seats: [Int: Seat] = [:]
    /// The last agent's VM stopping; a run admitted meanwhile boots only
    /// after it (never two VMs on one box's disks). `true` when it stopped.
    var stopping: Task<Bool, Never>?
    private let origin = ContinuousClock.now
    private let done: OneShot
    /// What the agents did, kept on the Mac for rv term (``BoxStepsMirror``).
    private let steps: BoxStepsMirror
    private var stepsLoop: Task<Void, Never>?
    /// When the steps were last read (``BoxActivity/now``).
    private var stepsPulledAt: Double = 0

    // MARK: Resting (``BoxRest``)

    /// Keys, output and port bytes; the first touch wakes a resting VM.
    nonisolated let activity = BoxActivity()

    enum Rest: Equatable {
        case awake
        /// The pause is under way; a wake asked meanwhile runs after it.
        case pausing
        /// Paused since this time (seconds since 1970).
        case resting(since: Double)
        case waking
    }

    var rest: Rest = .awake
    var wakeAsked = false
    /// The VM could not pause once: it is never asked again.
    var restUnavailable = false
    /// The guest's CPU and memory, read every ``BoxRest/readingSeconds``.
    var reader: Task<Void, Never>?
    var readings: [BoxRest.CPUReading] = []
    var bootedAt: Double = 0
    var peakAnon: UInt64 = 0
    /// rv term's reads, answered while the box rests (``BoxRest/answersFromCache(_:)``).
    private var answers: [String: (at: Double, run: BoxTurnRun)] = [:]
    /// Turns running in the guest now: no rest pauses one midway.
    var turnsRunning = 0
    /// Runs admitted whose agent has not started yet: the VM never rests
    /// under them (a pause between admission and exec failed the start
    /// with "container must be running", qa-b9-codex 22-23 Dec 2026).
    var startsUnderway = 0

    init(options: BoxHoldOptions, done: OneShot, boot: @escaping BoxBoot) {
        self.options = options
        self.boot = boot
        self.done = done
        steps = BoxStepsMirror(layout: options.boxLayout, folder: options.project)
    }

    private var now: Double {
        let elapsed = ContinuousClock.now - origin
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    // MARK: Requests

    func admit(_ request: BoxAttachRequest, from connection: BoxConnection) async {
        if request.schema == BoxAttachRequest.turnSchema {
            await turn(request, from: connection)
            return
        }
        if request.schema == BoxAttachRequest.browserSchema {
            await watchBrowser(request, from: connection)
            return
        }
        await awake()
        guard request.schema == 1, request.project == options.project, BoxAgentSeat.isAgentName(request.agent),
            let executable = request.command.first, executable.hasPrefix("/"),
            request.command.allSatisfy({ !$0.contains("\0") }),
            request.homeStage.map(BoxHomeStage.isToken) ?? true
        else {
            connection.refuse("the request does not match this project's box")
            return
        }
        guard request.image == options.image else {
            guard sessions.isEmpty else {
                connection.refuse("this project's box runs \(options.image); finish its agents to switch to \(request.image)")
                return
            }
            connection.refuse("the box was on \(options.image); it stopped for \(request.image). Run the command again.")
            await shutdown()
            return
        }
        switch core.admit(
            agent: request.agent, relayPorts: request.relayPorts, environment: request.environment, now: now)
        {
        case .refuse(let line):
            connection.refuse(line)
        case .reattach(let id):
            guard let session = sessions[id] else {
                connection.refuse("the detached session is gone")
                return
            }
            owners[ObjectIdentifier(connection)] = id
            _ = connection.send(.reattached)
            session.attach(connection)
            await connection.bind(session)
            await session.redraw()
            writeRoster()
        case .start(let id, let ordinal, let stopFirst, let action, let ending, let lane, let lanePorts):
            // Detached sessions whose rv services ended with their run:
            // they stop with the VM, which boots on this run's relays.
            for stale in ending {
                sessions.removeValue(forKey: stale)?.finishInput()
                owners = owners.filter { $0.value != stale }
                // Its lane goes with the old VM; never close a lane number
                // the next VM hands out again.
                seats[stale] = nil
            }
            if !ending.isEmpty {
                connection.note("the detached agent here ran behind rv services that ended with its run; it stopped, and this one starts on a fresh box")
            }
            let session = BoxSession(id: id, terminal: request.terminal, command: request.command, activity: activity)
            sessions[id] = session
            // A start is activity: the quiet clock begins again, and no
            // rest is decided until its agent runs.
            activity.touch()
            startsUnderway += 1
            defer { startsUnderway -= 1 }
            // Where a start's time goes, into holder.log: rv's host gives a
            // start 45 s to say "started" (qa-b9-codex, 23 Dec 2026).
            var steps = BoxStartSteps(agent: request.agent)
            owners[ObjectIdentifier(connection)] = id
            if action == .boot { bootsFor = id }
            // The seat is on the list from admission, before the VM boots:
            // a box starting now is never read as empty.
            writeRoster()
            session.attach(connection)
            await connection.bind(session)
            do {
                while let stopping {
                    guard await stopping.value else {
                        throw SetupError("the box's last VM did not stop in time; run the command again")
                    }
                }
                // The run left while the last VM stopped, and nobody waits
                // on the boot it was told to start.
                guard sessions[id] != nil || (bootsFor == id && sessions.isEmpty == false) else {
                    await stopIfUnused()
                    return
                }
                if stopFirst, await stopMachine() == false {
                    throw SetupError("the box's last VM did not stop in time; run the command again")
                }
                let booted = try await ensureMachine(action, request: request, connection: connection)
                steps.mark(action == .boot ? "boot" : "join")
                booted.setRelays(openPorts: core.openRelayPorts, lanesOpen: core.relaysOpen)
                if let line = BoxEgressCheck.refusal(
                    environment: request.environment, relayPorts: booted.plan.relayPorts + lanePorts)
                {
                    throw SetupError(line)
                }
                // The run left while the VM booted: with nobody else in
                // the box, the VM it booted stops now.
                guard sessions[id] != nil else {
                    if sessions.isEmpty { await stopIdleMachine() }
                    return
                }
                // A run with other rv services: its own ports on a spare lane.
                if let lane {
                    guard let opened = await booted.openLane(lane, ports: lanePorts) else {
                        throw SetupError("this box could not relay this agent's rv services; finish the other agents and run it again")
                    }
                    // The run left while its lane opened, and the lane's
                    // number may be another run's by now: only this one closes.
                    guard sessions[id] != nil else {
                        if sessions.isEmpty { await stopIdleMachine() } else { await booted.closeLane(opened) }
                        return
                    }
                    seats[id, default: Seat()].lane = opened
                }
                booted.browser?.addWay(id, request.proxyAddress)
                let directory = await seat(id, ordinal: ordinal, agent: request.agent, machine: booted, connection: connection)
                steps.mark("seat")
                let home = seats[id]?.home
                if let token = request.homeStage, await booted.stageHome(token: token, home: home) == false {
                    connection.note("rv's box home files (settings, login stand-in, git) did not reach the box; the agent starts without them")
                }
                steps.mark("home")
                // Where `rv undo` stops: the tree as this session found it,
                // in its own seat's record (found from its directory).
                // Not awaited; the agent's first checkpoint waits its turn.
                Task { _ = await booted.turn(.start, workingDirectory: directory) }
                var command = booted.sessionCommand(
                    for: request, name: "rv-\(request.agent)-\(id)", workingDirectory: directory, home: home)
                command.input = session.input
                command.output = BoxSessionOutput(session: session, stderr: false)
                if !request.terminal { command.errors = BoxSessionOutput(session: session, stderr: true) }
                // Joined to a VM that was resting: it runs again first.
                await awake()
                let process: any BoxGuestProcess
                do {
                    process = try await booted.command(command)
                } catch {
                    steps.mark("exec failed")
                    report(steps.line)
                    throw error
                }
                steps.mark("exec")
                // The run writes its handshake on `started` and answers
                // `proceed`: the handshake precedes any guest activity.
                guard connection.send(.started), await connection.waitProceed(), sessions[id] != nil else {
                    steps.mark("run gone")
                    report(steps.line)
                    await process.close()
                    throw SetupError("the run went away before the guest command started")
                }
                // From here the VM may hold work the Mac does not.
                guard BoxHomeProof.agentStarts(layout: options.boxLayout) else {
                    await process.close()
                    throw SetupError("rv can't write in \(options.boxLayout.homecoming), so this agent's work might not come home; it did not start")
                }
                do {
                    try await process.start()
                } catch {
                    await process.close()
                    throw SetupError("guest command \(executable) did not start: \(error)")
                }
                session.onSignInLink { [ports = booted.ports] in ports.signInLink($0) }
                await session.started(process)
                steps.mark("started")
                report(steps.line)
                Task { await self.watch(id, process) }
                startStepsLoop()
                // The run vanished while the command started: it ends too.
                guard sessions[id] != nil else {
                    try? await process.signal(SIGKILL)
                    return
                }
                if !booted.busyPublishPorts.isEmpty {
                    let ports = booted.busyPublishPorts.map(String.init).joined(separator: ", ")
                    connection.note("Mac ports already in use, not published: \(ports)")
                }
                // The detach keys came before the command was up.
                if session.detachAsked { detach(connection) }
            } catch {
                connection.refuse("\(error)")
                sessions[id] = nil
                owners[ObjectIdentifier(connection)] = nil
                if await endSession(id) == .stop { await stopIdleMachine() } else { await stopIfUnused() }
            }
            writeRoster()
        }
    }

    /// `rv undo` and rv term from the Mac (``BoxTurnCall``): one fixed verb
    /// in the guest, with only words that read back as their types, while
    /// agents run here, its output and status back. It takes
    /// no seat and boots nothing: with no agent running there is no turn
    /// to rewind.
    private func turn(_ request: BoxAttachRequest, from connection: BoxConnection) async {
        guard request.project == options.project, let target = request.turnTarget else {
            connection.refuse("the request does not match this project's box")
            return
        }
        let key = target.call.guestArguments(seat: target.seat).joined(separator: "\u{0}")
        let reads = BoxRest.answersFromCache(target.call.verb)
        if rest != .awake {
            // Nothing in a paused guest changed since an answer given
            // after its last activity: rv term's reads leave it resting.
            if reads, let cached = answers[key], cached.at >= activity.last {
                Self.reply(cached.run, to: connection)
                return
            }
            await awake()
        }
        guard case .warm(_) = core.warmth, let machine else {
            connection.refuse("no agent runs in this box now")
            return
        }
        // It changes the tree: an export already under way may miss it.
        if reads == false, BoxHomeProof.agentStarts(layout: options.boxLayout) == false {
            connection.refuse("rv can't write in \(options.boxLayout.homecoming); nothing changed")
            return
        }
        turnsRunning += 1
        let answer = await machine.turn(target.call, seat: target.seat)
        turnsRunning -= 1
        guard let run = answer else {
            connection.refuse("this box's image has no turn record yet; a newer rv agent image brings rv undo")
            return
        }
        if reads {
            if answers[key] == nil, answers.count >= BoxRest.cachedAnswers,
                let oldest = answers.min(by: { $0.value.at < $1.value.at })?.key
            {
                answers[oldest] = nil
            }
            answers[key] = (activity.now, run)
        } else {
            answers = [:]
        }
        Self.reply(run, to: connection)
    }

    private static func reply(_ run: BoxTurnRun, to connection: BoxConnection) {
        for frame in BoxAttachFrame.chunked(Array(run.stdout.utf8), BoxAttachFrame.stdout) { _ = connection.send(frame) }
        for frame in BoxAttachFrame.chunked(Array(run.stderr.utf8), BoxAttachFrame.stderr) { _ = connection.send(frame) }
        _ = connection.send(.exit(run.status))
        connection.shutdown()
    }

    func signal(_ number: Int32, from connection: BoxConnection) async {
        guard [SIGINT, SIGTERM, SIGHUP, SIGQUIT].contains(number),
            let id = owners[ObjectIdentifier(connection)], let process = sessions[id]?.process
        else { return }
        await awake()
        try? await process.signal(number)
    }

    /// The owner pressed the detach keys: the guest command keeps running,
    /// its output is kept for the reattach. Pressed while the command still
    /// starts, it counts once that is up (``admit(_:from:)``): the run reads
    /// no more keys after sending it.
    func detach(_ connection: BoxConnection) {
        guard let id = owners[ObjectIdentifier(connection)], let session = sessions[id], session.terminal else { return }
        guard session.process != nil else {
            session.askDetach()
            return
        }
        owners[ObjectIdentifier(connection)] = nil
        session.detach()
        connection.unbind()
        // The run stays up, parked: its rv runtime (proxy, gateway) is the
        // agent's while nobody watches, and it hears the agent's exit.
        session.park(connection)
        core.detach(id, parked: true)
        writeRoster()
        _ = connection.send(.detached)
    }

    /// The run's connection ended. Without a detach first, its guest
    /// command ends too: SIGHUP, then SIGKILL three seconds later.
    func connectionClosed(_ connection: BoxConnection) async {
        if machine?.browser?.detach(connection) == true { return }
        // A parked run that went: the agent's rv services went with it.
        for (id, session) in sessions where session.unpark(connection) {
            if session.isParked == false { core.unpark(id) }
            return
        }
        guard let id = owners.removeValue(forKey: ObjectIdentifier(connection)), let session = sessions[id] else { return }
        session.detach()
        session.finishInput()
        guard let process = session.process else {
            // Still booting or seating: the admission sees it gone.
            sessions[id] = nil
            if await endSession(id) == .stop { await stopIdleMachine() }
            return
        }
        await awake()
        try? await process.signal(SIGHUP)
        Task {
            try? await Task.sleep(for: .seconds(3))
            try? await process.signal(SIGKILL)
        }
    }

    /// Ends every agent as a closed terminal would (SIGHUP, then SIGKILL
    /// after three seconds): each exits the normal way, its tree exported
    /// for rv to bring home, and the last one stops the VM. Stops anyway
    /// after twenty seconds.
    func endAll() async {
        await awake()
        let processes = sessions.values.compactMap(\.process)
        guard processes.isEmpty == false else {
            await shutdown()
            return
        }
        for process in processes {
            try? await process.signal(SIGHUP)
        }
        Task {
            try? await Task.sleep(for: .seconds(3))
            for process in processes { try? await process.signal(SIGKILL) }
            try? await Task.sleep(for: .seconds(17))
            await self.shutdown()
        }
    }

    /// Stops everything and lets the holder exit.
    func shutdown() async {
        // A paused guest cannot write its disks out before the stop.
        await awake()
        reader?.cancel()
        reader = nil
        stepsLoop?.cancel()
        stepsLoop = nil
        for session in sessions.values { session.finishInput() }
        sessions = [:]
        owners = [:]
        seats = [:]
        unlink(options.boxLayout.seatRoster)
        booting?.cancel()
        if let machine {
            self.machine = nil
            await Self.stopWithin(machine, seconds: Self.stopLimit)
        }
        core.lost()
        done.signal(true)
    }

    /// While any agent runs: its new steps every two seconds (rv term's
    /// live run page). Ends by itself when no session is left. A resting
    /// box (``BoxRest``) is left alone: its paused guest answers nothing
    /// and has no new steps.
    private func startStepsLoop() {
        guard stepsLoop == nil else { return }
        stepsLoop = Task {
            while Task.isCancelled == false {
                try? await Task.sleep(for: .seconds(2))
                switch self.stepsTick() {
                case .end: return
                case .wait: continue
                case .pull(let machine):
                    await steps.pull(machine, final: false)
                    self.stepsPulled()
                }
            }
        }
    }

    private enum StepsTick {
        case end
        case wait
        case pull(any BoxGuestMachine)
    }

    /// Whether to read the agents' logs now. No session left (or no warm
    /// VM) ends the loop, in the same step so a session that starts next
    /// gets a new one. A resting box is never woken for it, and an idle
    /// one is not kept busy (``BoxRest``): a pull follows something the
    /// agent did, or ``stepsQuietSeconds`` without one. A pull counts as a
    /// turn, so no rest pauses the VM midway.
    private func stepsTick() -> StepsTick {
        guard sessions.isEmpty == false, case .warm(_) = core.warmth, let machine else {
            stepsLoop = nil
            return .end
        }
        guard rest == .awake, booting == nil else { return .wait }
        let now = activity.now
        guard activity.last > stepsPulledAt || now - stepsPulledAt >= Self.stepsQuietSeconds else { return .wait }
        stepsPulledAt = now
        turnsRunning += 1
        return .pull(machine)
    }

    private func stepsPulled() { turnsRunning -= 1 }

    /// A pull while the agent shows nothing (a quiet build): this often.
    static let stepsQuietSeconds: Double = 30

    /// How long a stop may take before the holder exits anyway: a VM that
    /// hangs in `container.stop()` (19 Dec: three older holders hung there
    /// for good after `rv box close`) must not keep its memory forever.
    /// The holder's exit ends the VM with it; its disks are repaired at
    /// the next start.
    static let stopLimit: Duration = .seconds(30)
    /// How long a boot that everybody left may take to end by itself (a
    /// first start copies the project in) before the holder exits over it.
    static let leftBootLimit: Duration = .seconds(180)
    /// How long a joining run waits for the boot another run was told to
    /// start (50 ms polls: 30 s).
    static let joinBootPolls = 600

    /// Whether the VM stopped within `limit`.
    @discardableResult
    static func stopWithin(_ machine: any BoxGuestMachine, seconds limit: Duration) async -> Bool {
        let finished = Mutex(false)
        Task {
            await machine.stop()
            finished.withLock { $0 = true }
        }
        let deadline = ContinuousClock.now + limit
        while finished.withLock({ $0 }) == false, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        return finished.withLock { $0 }
    }

    /// A line for every session still starting (box ports opened on the Mac).
    private func noteAll(_ line: String) {
        for session in sessions.values { session.noteWhileStarting(line) }
    }

    // MARK: Internals

    private func ensureMachine(
        _ action: BoxVMAction, request: BoxAttachRequest, connection: BoxConnection
    ) async throws -> any BoxGuestMachine {
        switch action {
        case .boot:
            guard let boot = slot.begin() else {
                throw SetupError("the box's last VM is still stopping; run the command again")
            }
            let task = Task { [options, activity, start = self.boot] in
                try await start(options, request, activity) { connection.note($0) }
            }
            booting = task
            do {
                let booted = try await task.value
                // Everybody left while it booted: ``stopMachine()`` has it.
                guard slot.booted(boot) else { throw SetupError("the run went away while its box started") }
                booting = nil
                machine = booted
                // The boot copied or refreshed the guest tree from the box
                // volume: the launch's record of that volume is now what
                // the guest holds, the baseline its edits come home against.
                let layout = options.boxLayout
                _ = rename(layout.homecomingNextBaseline, layout.homecomingBaseline)
                // An archive nobody brought home reads against the baseline
                // it was made with; the VM's disk has all it holds.
                unlink(layout.homecomingArchive)
                booted.ports.onNote { [weak self] line in Task { await self?.noteAll(line) } }
                booted.ports.onChange { [weak self] in Task { await self?.writeRoster() } }
                core.ready(now: now)
                bootedAt = activity.now
                peakAnon = 0
                readings = []
                answers = [:]
                scheduleReading()
                return booted
            } catch {
                if slot.failed(boot) {
                    booting = nil
                    core.lost()
                }
                throw error
            }
        case .reattach:
            guard let machine else { throw SetupError("the box VM is gone") }
            return machine
        case .nothing:
            // Another run was told to boot and may not have started it yet
            // (both waited on the same stop): wait for its boot a while.
            for _ in 0..<Self.joinBootPolls {
                if let booting { return try await booting.value }
                if let machine { return machine }
                if stopping == nil, core.sessions.count <= 1 { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw SetupError("the box VM is not running")
        case .stop:
            throw SetupError("the box VM is stopping")
        }
    }

    /// The working directory: the project for the first agent; for each
    /// one that joins while others run, a git worktree beside it on its
    /// own branch, `rv/<agent>-<n>`, with its own home. A project that is
    /// not a git repository has no worktrees: the agent shares the tree
    /// (rv asked the owner before it started), still with its own home.
    private func seat(
        _ id: Int, ordinal: Int, agent: String, machine: any BoxGuestMachine, connection: BoxConnection
    ) async -> String {
        guard let directory = BoxAgentSeat.workingDirectory(projectPath: options.project, agent: agent, ordinal: ordinal),
            directory != options.project, let name = BoxAgentSeat.seatName(agent: agent, ordinal: ordinal),
            let branch = BoxAgentSeat.branch(agent: agent, ordinal: ordinal)
        else { return options.project }
        let home = BoxAgentSeat.homeDirectory(home: machine.plan.home, seat: name)
        // Its own home either way: the staged files name its own rv services.
        seats[id, default: Seat()].home = home
        // No git: it shares the project's files; rv's Ready row says so.
        guard await machine.prepareSeat(directory, branch: branch, home: home) else { return options.project }
        seats[id, default: Seat()].worktree = (directory: directory, name: name, branch: branch)
        connection.note(BoxSeatLines.joined(branch: branch))
        return directory
    }

    /// Closes the session's lane, if it had one, and forgets its seat.
    private func releaseSeat(_ id: Int) async {
        guard let seat = seats.removeValue(forKey: id) else { return }
        if let lane = seat.lane { await machine?.closeLane(lane) }
    }

    /// The seats as `rv box list` reads them (``BoxSeatRoster``). An
    /// empty list stays written while the holder runs: it is how doctor
    /// and `rv box close` prove nobody is in a VM before turning it off
    /// (only `shutdown` removes the file).
    func writeRoster() {
        let layout = options.boxLayout
        var since: Double?
        if case .resting(let at) = rest { since = at }
        let roster = BoxSeatRoster.of(
            core, branches: seats.compactMapValues { $0.worktree?.branch }, holderPID: getpid(), restingSince: since,
            ports: machine?.ports.openPorts ?? [])
        guard let data = try? JSONEncoder().encode(roster) else { return }
        try? writeAtomically(String(decoding: data, as: UTF8.self), to: layout.seatRoster)
    }

    private func watch(_ id: Int, _ process: any BoxGuestProcess) async {
        let status: Int32
        do {
            status = MicroVMExit.status(fromGuest: try await process.wait())
        } catch {
            status = 255
        }
        await process.close()
        // Homecoming (1.8): the tree goes beside the disks before the run
        // hears the exit, so rv finds it when the runtime ends. A joining
        // agent's worktree goes as a bundle of its branch instead: the
        // tree is still the other agents' to finish.
        if sessions[id] != nil, let machine {
            // What the agent did up to its exit, before the VM may stop. A
            // resting VM is not woken for it: its logs come at the next start.
            if rest == .awake {
                turnsRunning += 1
                await steps.pull(machine, final: true)
                turnsRunning -= 1
            }
            let layout = options.boxLayout
            // The last agent's export holds all that any of them did
            // (``BoxHomeProof``). What it covers is read before it begins:
            // an agent that starts meanwhile is not in it.
            let last = sessions.count == 1
            let covers = last ? BoxHomeProof.session(layout: layout) : nil
            let worktree = seats[id]?.worktree
            if let worktree,
                await machine.exportSeat(worktree: worktree.directory, seat: worktree.name, to: layout) == false
            {
                sessions[id]?.note("\(worktree.branch) could not be left for rv to bring home; it stays in the box")
            }
            // The last one out leaves the tree too, even from a worktree: it
            // could reach the tree, and an earlier agent's export may have
            // failed.
            if worktree == nil || last {
                if await machine.exportProject(to: layout) == false {
                    sessions[id]?.note("the box's edits could not be left for rv to bring home; they stay in the box")
                } else if let covers {
                    BoxHomeProof.exported(layout: layout, session: covers)
                }
            }
        }
        sessions[id]?.finish(status: status)
        sessions[id] = nil
        owners = owners.filter { $0.value != id }
        if await endSession(id) == .stop { await stopIdleMachine() }
    }

    /// Ends `id` everywhere: its lane closes and its seat goes, the
    /// bookkeeping drops it, and the roster follows. A boot relay whose
    /// port no live session relays any more shuts (the run that brought it
    /// left; its Mac port may change hands); with no session left, a VM
    /// kept warm shuts every relay and lane until the next run.
    private func endSession(_ id: Int) async -> BoxVMAction {
        await releaseSeat(id)
        machine?.browser?.dropWay(id)
        let action = core.end(id, now: now)
        machine?.setRelays(openPorts: core.openRelayPorts, lanesOpen: core.relaysOpen)
        writeRoster()
        return action
    }

    /// The last session ended: the VM stops, its guest processes and its
    /// relays to Mac ports with it, and the holder exits. The run that
    /// started this holder no longer kills it when it ends (rv spares the
    /// box holder so joined agents keep their VM), so this stop is the one
    /// that frees the VM: bounded like ``shutdown()``.
    private func stopIdleMachine() async {
        await awake()
        // The last agent to work left while another run was starting, so no
        // export was marked as holding everything, and that run never
        // started: the tree leaves now, before its VM stops.
        let layout = options.boxLayout
        if let machine, let covers = BoxHomeProof.session(layout: layout),
            BoxHomeProof.isExported(layout: layout, session: covers) == false,
            await machine.exportProject(to: layout)
        {
            BoxHomeProof.exported(layout: layout, session: covers)
        }
        reader?.cancel()
        reader = nil
        // A VM that would not stop: the holder exits (the VM ends with
        // it), and a run that came meanwhile was told to start again.
        guard await stopMachine() else {
            await shutdown()
            return
        }
        await stopIfUnused()
    }

    /// Stops the VM, or the boot under way that everybody left: that one
    /// ends first (a boot cut short may leave its container behind), then
    /// its VM stops. A run admitted meanwhile waits on ``stopping``. True
    /// once no VM is on the box's disks.
    private func stopMachine() async -> Bool {
        guard slot.vacate() else {
            guard let stopping else { return true }
            return await stopping.value
        }
        let left = booting
        let running = machine
        booting = nil
        machine = nil
        let stop = Task { () -> Bool in
            let stopped = await Self.stop(running, orBoot: left)
            // Before anyone waiting on this goes on.
            if stopped { slot.stopped() }
            stopping = nil
            return stopped
        }
        stopping = stop
        return await stop.value
    }

    private static func stop(
        _ running: (any BoxGuestMachine)?, orBoot left: Task<any BoxGuestMachine, Error>?
    ) async -> Bool {
        var last = running
        if let left {
            switch await settled(left, within: leftBootLimit) {
            case nil: return false
            case .failure?: return true
            case .success(let late)?: last = late
            }
        }
        guard let last else { return true }
        return await stopWithin(last, seconds: stopLimit)
    }

    /// How `boot` ended, or nil when it still runs after `limit`.
    private static func settled(
        _ boot: Task<any BoxGuestMachine, Error>, within limit: Duration
    ) async -> Result<any BoxGuestMachine, any Error>? {
        let ended = Mutex<Result<any BoxGuestMachine, any Error>?>(nil)
        Task {
            let result = await boot.result
            ended.withLock { $0 = result }
        }
        let deadline = ContinuousClock.now + limit
        while ended.withLock({ $0 == nil }), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        return ended.withLock { $0 }
    }
}
