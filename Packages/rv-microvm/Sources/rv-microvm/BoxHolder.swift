import Containerization
import ContainerizationOS
import Darwin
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
    private let options: BoxHoldOptions
    private var core = BoxWarmHolder()
    private var machine: BoxMachine?
    private var booting: Task<BoxMachine, Error>?
    /// The one VM on this box's disks: a boot waits for the last to end.
    private var slot = BoxVMSlot()
    /// The run last told to boot. It boots though it left meanwhile when
    /// another run joined on that boot.
    private var bootsFor: Int?
    private var sessions: [Int: BoxSession] = [:]
    private var owners: [ObjectIdentifier: Int] = [:]
    /// Joining sessions' seats: worktree, branch, home, and the guest relay
    /// of the lane they took.
    private var seats: [Int: Seat] = [:]
    /// The last agent's VM stopping; a run admitted meanwhile boots only
    /// after it (never two VMs on one box's disks). `true` when it stopped.
    private var stopping: Task<Bool, Never>?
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

    private enum Rest: Equatable {
        case awake
        /// The pause is under way; a wake asked meanwhile runs after it.
        case pausing
        /// Paused since this time (seconds since 1970).
        case resting(since: Double)
        case waking
    }

    private var rest: Rest = .awake
    private var wakeAsked = false
    /// The VM could not pause once: it is never asked again.
    private var restUnavailable = false
    /// The guest's CPU and memory, read every ``BoxRest/readingSeconds``.
    private var reader: Task<Void, Never>?
    private var readings: [BoxRest.CPUReading] = []
    private var bootedAt: Double = 0
    private var peakAnon: UInt64 = 0
    /// rv term's reads, answered while the box rests (``BoxRest/answersFromCache(_:)``).
    private var answers: [String: (at: Double, run: BoxMachine.TurnRun)] = [:]
    /// Turns running in the guest now: no rest pauses one midway.
    private var turnsRunning = 0
    /// Runs admitted whose agent has not started yet: the VM never rests
    /// under them (a pause between admission and exec failed the start
    /// with "container must be running", qa-b9-codex 22-23 Dec 2026).
    private var startsUnderway = 0

    init(options: BoxHoldOptions, done: OneShot) {
        self.options = options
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
                var configuration = booted.processConfiguration(for: request, workingDirectory: directory, home: home)
                configuration.stdin = BoxSessionInput(session: session)
                configuration.stdout = BoxSessionOutput(session: session, stderr: false)
                if !request.terminal { configuration.stderr = BoxSessionOutput(session: session, stderr: true) }
                // Joined to a VM that was resting: it runs again first.
                await awake()
                let process: LinuxProcess
                do {
                    process = try await booted.container.exec(
                        "rv-\(request.agent)-\(id)-\(UInt32.random(in: 0...UInt32.max))", configuration: configuration)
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
                    try? await process.delete()
                    throw SetupError("the run went away before the guest command started")
                }
                // From here the VM may hold work the Mac does not.
                guard BoxHomeProof.agentStarts(layout: options.boxLayout) else {
                    try? await process.delete()
                    throw SetupError("rv can't write in \(options.boxLayout.homecoming), so this agent's work might not come home; it did not start")
                }
                do {
                    try await process.start()
                } catch {
                    try? await process.delete()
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
                    try? await process.kill(Signal(rawValue: SIGKILL))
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

    /// `rv browser` on the Mac: the person watches the box's browser, and
    /// may take over. Takes no seat and boots nothing.
    private func watchBrowser(_ request: BoxAttachRequest, from connection: BoxConnection) async {
        guard request.project == options.project else {
            connection.refuse("the request does not match this project's box")
            return
        }
        await awake()
        guard case .warm(_) = core.warmth, let machine else {
            connection.refuse("no agent runs in this box now")
            return
        }
        guard let browser = machine.browser else {
            connection.refuse(BoxBrowser.missingLine)
            return
        }
        _ = connection.send(.started)
        browser.attach(connection)
    }

    private static func reply(_ run: BoxMachine.TurnRun, to connection: BoxConnection) {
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
        let signal = Signal(rawValue: number)
        try? await process.kill(signal.linuxSignal() ?? signal)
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
        try? await process.kill(Signal(rawValue: SIGHUP))
        Task {
            try? await Task.sleep(for: .seconds(3))
            try? await process.kill(Signal(rawValue: SIGKILL))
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
            try? await process.kill(Signal(rawValue: SIGHUP))
        }
        Task {
            try? await Task.sleep(for: .seconds(3))
            for process in processes { try? await process.kill(Signal(rawValue: SIGKILL)) }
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
        case pull(BoxMachine)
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
    static func stopWithin(_ machine: BoxMachine, seconds limit: Duration) async -> Bool {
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

    /// A line for every attached session (box ports opened on the Mac).
    private func noteAll(_ line: String) {
        for session in sessions.values { session.note(line) }
    }

    // MARK: Internals

    private func ensureMachine(
        _ action: BoxVMAction, request: BoxAttachRequest, connection: BoxConnection
    ) async throws -> BoxMachine {
        switch action {
        case .boot:
            guard let boot = slot.begin() else {
                throw SetupError("the box's last VM is still stopping; run the command again")
            }
            let options = self.options
            let task = Task {
                try await BoxMachine.boot(options, request: request, activity: activity, note: { connection.note($0) })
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
    private func seat(_ id: Int, ordinal: Int, agent: String, machine: BoxMachine, connection: BoxConnection) async -> String {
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
    private func writeRoster() {
        let layout = options.boxLayout
        var since: Double?
        if case .resting(let at) = rest { since = at }
        let roster = BoxSeatRoster.of(
            core, branches: seats.compactMapValues { $0.worktree?.branch }, holderPID: getpid(), restingSince: since,
            ports: machine?.ports.openPorts ?? [])
        guard let data = try? JSONEncoder().encode(roster) else { return }
        try? writeAtomically(String(decoding: data, as: UTF8.self), to: layout.seatRoster)
    }

    private func watch(_ id: Int, _ process: LinuxProcess) async {
        let status: Int32
        do {
            status = MicroVMExit.status(fromGuest: try await process.wait().exitCode)
        } catch {
            status = 255
        }
        try? await process.delete()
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

    private static func stop(_ running: BoxMachine?, orBoot left: Task<BoxMachine, Error>?) async -> Bool {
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
        _ boot: Task<BoxMachine, Error>, within limit: Duration
    ) async -> Result<BoxMachine, any Error>? {
        let ended = Mutex<Result<BoxMachine, any Error>?>(nil)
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

    // MARK: Resting

    /// Wakes a resting VM and waits until it runs (ten seconds at most):
    /// every path that reaches into the guest calls this first.
    private func awake() async {
        for _ in 0..<200 {
            switch rest {
            case .awake: return
            case .resting: await wake()
            case .pausing, .waking: try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// The first key, paste, resize, signal or port byte after a rest.
    /// Silent: the agent's tab just answers.
    func wake() async {
        switch rest {
        case .awake, .waking:
            return
        case .pausing:
            wakeAsked = true
            return
        case .resting:
            break
        }
        rest = .waking
        activity.disarm()
        if let machine {
            do {
                try await machine.wake()
            } catch {
                // A VM that will not resume is gone: end it as a crash would.
                report("the resting box VM did not wake (\(error)); stopping it")
                rest = .awake
                await shutdown()
                return
            }
        }
        rest = .awake
        readings = []
        writeRoster()
        scheduleReading()
    }

    private func scheduleReading() {
        reader?.cancel()
        reader = Task { [weak self] in
            try? await Task.sleep(for: .seconds(BoxRest.readingSeconds))
            guard !Task.isCancelled else { return }
            await self?.read()
        }
    }

    /// One reading of the guest's programs: a line of the memory log
    /// (``BoxMemoryLog``), and the CPU that decides a rest.
    private func read() async {
        reader = nil
        guard rest == .awake, let machine, booting == nil, !sessions.isEmpty else { return }
        guard let usage = await machine.usage() else {
            scheduleReading()
            return
        }
        guard rest == .awake, self.machine === machine else { return }
        let now = activity.now
        if turnsRunning > 0 || startsUnderway > 0 {
            scheduleReading()
            return
        }
        peakAnon = max(peakAnon, usage.anonBytes)
        logMemory(usage, upSeconds: now - bootedAt)
        readings = BoxRest.kept(readings + [BoxRest.CPUReading(at: now, usedMicros: usage.cpuMicros)], now: now)
        let look = BoxRest.Look(
            agents: sessions.count, unattended: sessions.values.count { $0.waitsForPerson == false },
            awake: !restUnavailable, lastActivity: activity.last, readings: readings)
        guard BoxRest.shouldRest(look, now: now) else {
            scheduleReading()
            return
        }
        await restNow(machine)
    }

    /// Pauses the VM. A touch from here on wakes it: armed before the
    /// pause, and checked again after it for one that came meanwhile.
    private func restNow(_ machine: BoxMachine) async {
        let decidedAt = activity.last
        rest = .pausing
        wakeAsked = false
        activity.arm()
        do {
            try await machine.rest()
        } catch {
            activity.disarm()
            rest = .awake
            restUnavailable = true
            report("the box VM cannot rest (\(error)); it stays awake")
            scheduleReading()
            return
        }
        rest = .resting(since: Date().timeIntervalSince1970)
        writeRoster()
        if wakeAsked || activity.last > decidedAt { await wake() }
    }

    /// Appends one reading to the memory log beside the boxes' disks.
    private func logMemory(_ usage: BoxGuestUsage, upSeconds: Double) {
        let row = BoxMemoryLog.row(
            usage, at: Date().timeIntervalSince1970, project: options.project,
            agents: core.sessions.map(\.agent), vmMiB: options.memoryMiB, upSeconds: upSeconds,
            peakAnonBytes: peakAnon)
        guard var line = try? JSONEncoder().encode(row) else { return }
        line.append(0x0a)
        BoxMemoryLogFile.append(line, to: options.layout.root.appendingPathComponent(BoxMemoryLog.fileName).path)
    }

    /// A failed first boot leaves nothing to hold: exit, and the next run
    /// starts a fresh holder.
    private func stopIfUnused() async {
        if machine == nil, booting == nil, stopping == nil, sessions.isEmpty { await shutdown() }
    }
}

// MARK: - Sessions

/// What a joining session took beyond the project tree.
struct Seat {
    /// Its worktree, seat name and branch; nil in the shared tree.
    var worktree: (directory: String, name: String, branch: String)?
    var home: String?
    var lane: BoxOpenLane?
}

/// A relay lane a session took, and the guest relay listening for it.
struct BoxOpenLane: Sendable {
    let lease: BoxLaneTargets.Lease
    let relay: LinuxProcess
}

/// One agent's guest command and where its output goes.
final class BoxSession: Sendable {
    let id: Int
    let terminal: Bool
    let input: AsyncStream<Data>
    private let command: [String]
    /// The agent's output counts as the box being busy (``BoxRest``).
    private let activity: BoxActivity?
    private let inputContinuation: AsyncStream<Data>.Continuation

    private struct State {
        var connection: BoxConnection?
        var backlog = BoxOutputBacklog()
        var process: LinuxProcess?
        var size: (columns: UInt16, rows: UInt16)?
        /// The agent's terminal modes as its output sets them, and as they
        /// were when its run stepped away (the run turned them off then).
        var modes = BoxTerminalModes()
        var modesAtDetach: BoxTerminalModes?
        /// Runs that stepped away from this session and stay up for it.
        var parked: [BoxConnection] = []
        /// Its terminal sent something.
        var typed = false
        /// The end of its last output, so a sign-in link split over two
        /// reads is still found (``BoxSignInLink``).
        var tail: [UInt8] = []
        var signIn: (@Sendable (Int) -> Void)?
        var signInPorts: Set<Int> = []
        /// The detach keys came before the guest command was up.
        var detachAsked = false
    }

    private let state = Mutex(State())

    init(id: Int, terminal: Bool, command: [String], activity: BoxActivity? = nil) {
        self.id = id
        self.terminal = terminal
        self.command = command
        self.activity = activity
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .unbounded)
        input = stream
        inputContinuation = continuation
    }

    var process: LinuxProcess? { state.withLock { $0.process } }

    var detachAsked: Bool { state.withLock { $0.detachAsked } }
    func askDetach() { state.withLock { $0.detachAsked = true } }

    /// Quiet, it waits on the person at its terminal (``BoxRest``).
    var waitsForPerson: Bool {
        BoxRest.waitsForPerson(terminal: terminal, typed: state.withLock { $0.typed }, command: command)
    }

    /// Where the callback ports of the agent's sign-in links go (the
    /// box's port forwarder opens them with no question).
    func onSignInLink(_ found: @escaping @Sendable (Int) -> Void) {
        state.withLock { $0.signIn = found }
    }

    /// Guest output: to the attached run, else into the backlog. Sent
    /// under the lock, so a reattach's backlog always precedes new output.
    func emit(_ data: Data, stderr: Bool) {
        activity?.touch()
        let (found, ports) = state.withLock { state -> ((@Sendable (Int) -> Void)?, [Int]) in
            guard let signIn = state.signIn else { return (nil, []) }
            let seen = state.tail + Array(data)
            state.tail = Array(seen.suffix(BoxSignInLink.keptBytes))
            let marker = Array(BoxSignInLink.marker.utf8)
            guard seen.count >= marker.count,
                (0...(seen.count - marker.count)).contains(where: { seen[$0..<($0 + marker.count)].elementsEqual(marker) })
            else { return (nil, []) }
            let ports = BoxSignInLink.ports(in: String(decoding: seen, as: UTF8.self))
                .filter { state.signInPorts.insert($0).inserted }
            return (signIn, ports)
        }
        if let found { ports.forEach(found) }
        state.withLock { state in
            if terminal, stderr == false { state.modes.feed(Array(data)) }
            guard let connection = state.connection else {
                state.backlog.append(Array(data))
                return
            }
            for frame in BoxAttachFrame.chunked(Array(data), stderr ? BoxAttachFrame.stderr : BoxAttachFrame.stdout) {
                guard connection.send(frame) else { break }
            }
        }
    }

    func attach(_ connection: BoxConnection) {
        state.withLock { state in
            state.connection = connection
            // Coming back: the agent's modes as it left them, before
            // what it drew meanwhile and its repaint.
            let restoring = state.modesAtDetach.map(\.restoring) ?? []
            state.modesAtDetach = nil
            let replay = restoring + state.backlog.drain()
            for frame in BoxAttachFrame.chunked(replay, BoxAttachFrame.stdout) {
                guard connection.send(frame) else { break }
            }
        }
    }

    func detach() {
        state.withLock { state in
            state.connection = nil
            state.modesAtDetach = state.modes
        }
    }

    /// One line to the attached run, if any.
    func note(_ line: String) {
        state.withLock { $0.connection }?.note(line)
    }

    func yieldInput(_ data: Data) {
        state.withLock { $0.typed = true }
        inputContinuation.yield(data)
    }

    func finishInput() { inputContinuation.finish() }

    func started(_ process: LinuxProcess) async {
        let size = state.withLock { state -> (columns: UInt16, rows: UInt16)? in
            state.process = process
            return state.size
        }
        if terminal, let size {
            try? await process.resize(to: Terminal.Size(width: size.columns, height: size.rows))
        }
    }

    func resize(columns: UInt16, rows: UInt16) async {
        let process = state.withLock { state -> LinuxProcess? in
            state.size = (columns, rows)
            return state.process
        }
        guard terminal, let process, columns > 0, rows > 0 else { return }
        try? await process.resize(to: Terminal.Size(width: columns, height: rows))
    }

    /// A reattached TUI repaints on SIGWINCH, which only a size change
    /// sends: step one row down and back.
    func redraw() async {
        let (process, size) = state.withLock { ($0.process, $0.size) }
        guard terminal, let process, let size, size.rows > 1, size.columns > 0 else { return }
        try? await process.resize(to: Terminal.Size(width: size.columns, height: size.rows - 1))
        try? await process.resize(to: Terminal.Size(width: size.columns, height: size.rows))
    }

    func finish(status: Int32) {
        let connections = state.withLock { state -> [BoxConnection] in
            defer {
                state.connection = nil
                state.parked = []
            }
            return (state.connection.map { [$0] } ?? []) + state.parked
        }
        inputContinuation.finish()
        for connection in connections {
            _ = connection.send(.exit(status))
            connection.shutdown()
        }
    }

    func park(_ connection: BoxConnection) {
        state.withLock { $0.parked.append(connection) }
    }

    /// False when `connection` was not one of this session's parked runs.
    func unpark(_ connection: BoxConnection) -> Bool {
        state.withLock { state in
            let before = state.parked.count
            state.parked.removeAll { $0 === connection }
            return state.parked.count != before
        }
    }

    var isParked: Bool { state.withLock { $0.parked.isEmpty == false } }
}

struct BoxSessionInput: ReaderStream {
    let session: BoxSession
    func stream() -> AsyncStream<Data> { session.input }
}

struct BoxSessionOutput: Writer {
    let session: BoxSession
    let stderr: Bool
    func write(_ data: Data) throws { session.emit(data, stderr: stderr) }
    func close() throws {}
}

// MARK: - Connections

/// One `rv-microvm run` on the holder's socket.
///
/// Sending never blocks: frames go into a bounded ``BoxOutboundQueue`` and
/// this connection's own writer thread writes them, so a run that stops
/// reading stalls only that thread, never a session's lock or the holder.
/// One that falls ``BoxOutboundQueue/defaultLimit`` behind is dropped (its
/// socket shut down, as if it went away). The descriptor is closed once
/// both the reader and the writer are done with it.
final class BoxConnection: Sendable {
    private let fd: Int32

    private struct Outbound {
        var queue = BoxOutboundQueue()
        /// Takes no more frames: the connection is ending.
        var closing = false
        var shutDown = false
        /// Reader and writer each end once; the second closes `fd`.
        var ended = 0
    }

    private let outbound = Mutex(Outbound())
    private let wake = DispatchSemaphore(value: 0)

    private struct State {
        var session: BoxSession?
        var pendingInput: [Data] = []
        var inputClosed = false
        var size: (columns: UInt16, rows: UInt16)?
        var unbound = false
        /// The box's browser, when this is a person watching it.
        var browser: BoxBrowserGuest?
    }

    private let state = Mutex(State())
    private let proceeded = OneShot()

    init(fd: Int32) {
        self.fd = fd
        SocketBridge.suppressSigpipe(fd)
        Thread.detachNewThread { [self] in self.writeLoop() }
    }

    /// False once the run is gone, ending, or dropped for falling behind.
    @discardableResult
    func send(_ frame: BoxAttachFrame) -> Bool {
        let (accepted, overflowed) = outbound.withLock { outbound -> (Bool, Bool) in
            guard !outbound.closing else { return (false, false) }
            if outbound.queue.push(frame.encoded) { return (true, false) }
            return (false, true)
        }
        if overflowed { abort() }
        if accepted { wake.signal() }
        return accepted
    }

    func note(_ line: String) { _ = send(.note(Array(line.utf8))) }

    func refuse(_ line: String) {
        // Also into holder.log (this holder's stderr), with the time: the
        // run's own copy of the reason reaches no screen when rv's host
        // gives up first (21 Dec 2026).
        report("\(ISO8601DateFormatter().string(from: Date())) refused a start: \(line)")
        _ = send(.refused(Array(line.utf8)))
        shutdown()
    }

    /// Stdin and size frames go to `session` from now on, in arrival order.
    func bind(_ session: BoxSession) async {
        let size = state.withLock { state -> (columns: UInt16, rows: UInt16)? in
            guard !state.unbound else { return nil }
            state.session = session
            for chunk in state.pendingInput { session.yieldInput(chunk) }
            state.pendingInput = []
            if state.inputClosed, !session.terminal { session.finishInput() }
            return state.size
        }
        if let size { await session.resize(columns: size.columns, rows: size.rows) }
    }

    /// Stdin goes to the box's browser from now on, in arrival order.
    func bind(browser: BoxBrowserGuest) {
        state.withLock { state in
            for chunk in state.pendingInput { browser.hear(chunk, from: self) }
            state.pendingInput = []
            state.browser = browser
        }
    }

    /// After a detach: this run's input no longer reaches the session.
    func unbind() {
        state.withLock { state in
            state.session = nil
            state.unbound = true
        }
    }

    func deliverInput(_ data: Data) {
        state.withLock { state in
            if let browser = state.browser {
                browser.hear(data, from: self)
            } else if let session = state.session {
                session.yieldInput(data)
            } else if !state.unbound {
                state.pendingInput.append(data)
            }
        }
    }

    func deliverInputClosed() {
        state.withLock { state in
            state.inputClosed = true
            // A terminal's end of input is the run going away, handled by
            // connectionClosed; only a pipe's EOF reaches the guest.
            if let session = state.session, !session.terminal { session.finishInput() }
        }
    }

    func resize(columns: UInt16, rows: UInt16) {
        let session = state.withLock { state -> BoxSession? in
            state.size = (columns, rows)
            return state.session
        }
        if let session { Task { await session.resize(columns: columns, rows: rows) } }
    }

    func proceed() { proceeded.signal(true) }

    func waitProceed() async -> Bool { await proceeded.wait() }

    /// Ends both directions once what is queued is written (five seconds
    /// at most); the reader then sees EOF and closes.
    func shutdown() {
        outbound.withLock { $0.closing = true }
        wake.signal()
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [self] in abort() }
    }

    /// Ends both directions now; what is queued is dropped.
    private func abort() {
        outbound.withLock { outbound in
            outbound.closing = true
            outbound.queue = BoxOutboundQueue()
            // `ended == 2`: the descriptor is closed, maybe reused already.
            guard !outbound.shutDown, outbound.ended < 2 else { return }
            outbound.shutDown = true
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
        wake.signal()
    }

    /// Called once by the reader after EOF.
    func close() {
        proceeded.signal(false)
        abort()
        endSide()
    }

    private func endSide() {
        outbound.withLock { outbound in
            outbound.ended += 1
            if outbound.ended == 2 { _ = Darwin.close(fd) }
        }
    }

    /// Writes queued frames, outside every lock, until the connection
    /// ends; then shuts the socket down (the reader sees EOF) and ends.
    private func writeLoop() {
        while true {
            wake.wait()
            let batch = outbound.withLock { $0.queue.takeAll() }
            for frame in batch where !writeAll(fd, frame) {
                abort()
                break
            }
            let done = outbound.withLock { outbound -> Bool in
                guard outbound.closing, outbound.queue.isEmpty else { return false }
                if !outbound.shutDown {
                    outbound.shutDown = true
                    _ = Darwin.shutdown(fd, SHUT_RDWR)
                }
                return true
            }
            if done {
                endSide()
                return
            }
        }
    }

    /// Reads frames until EOF and hands them to `holder`. Runs on its own
    /// thread for the connection's lifetime.
    func readLoop(holder: BoxHolder) {
        var decoder = BoxAttachFrame.Decoder()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var requested = false
        reading: while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            decoder.feed(Array(buffer[0..<count]))
            while true {
                guard case .success(let decoded) = decoder.next() else { break reading }
                guard let frame = decoded else { break }
                switch frame {
                case .request(let bytes):
                    guard !requested,
                        let request = try? JSONDecoder().decode(BoxAttachRequest.self, from: Data(bytes))
                    else { break reading }
                    requested = true
                    // rv term's reads (turns) never count as the person
                    // being back; an agent starting or joining does.
                    if request.schema != BoxAttachRequest.turnSchema { holder.activity.touch() }
                    Task { await holder.admit(request, from: self) }
                case .stdin(let bytes):
                    // The first key wakes a resting box (``BoxActivity``).
                    holder.activity.touch()
                    deliverInput(Data(bytes))
                case .stdinClosed:
                    holder.activity.touch()
                    deliverInputClosed()
                case .resize(let columns, let rows):
                    holder.activity.touch()
                    resize(columns: columns, rows: rows)
                case .signal(let number):
                    holder.activity.touch()
                    Task { await holder.signal(number, from: self) }
                case .detach:
                    Task { await holder.detach(self) }
                case .proceed:
                    proceed()
                default:
                    break reading
                }
            }
        }
        close()
        Task { await holder.connectionClosed(self) }
    }
}

/// A value set once, awaited by any number of tasks.
final class OneShot: Sendable {
    private struct State {
        var value: Bool?
        var waiters: [CheckedContinuation<Bool, Never>] = []
    }

    private let state = Mutex(State())

    func signal(_ value: Bool) {
        let waiters = state.withLock { state -> [CheckedContinuation<Bool, Never>] in
            guard state.value == nil else { return [] }
            state.value = value
            defer { state.waiters = [] }
            return state.waiters
        }
        waiters.forEach { $0.resume(returning: value) }
    }

    func wait() async -> Bool {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> Bool? in
                if let value = state.value { return value }
                state.waiters.append(continuation)
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

/// Writes every byte or returns false (EPIPE included: SIGPIPE is ignored
/// and SO_NOSIGPIPE set).
func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
    var offset = 0
    while offset < bytes.count {
        let written = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + offset, bytes.count - offset) }
        if written < 0, errno == EINTR { continue }
        guard written > 0 else { return false }
        offset += written
    }
    return true
}

// MARK: - The holder process

/// `rv-microvm hold`: binds the project's socket, tells its starter it is
/// ready on `readyDescriptor`, then serves until the VM stops.
struct BoxHolderMain {
    let options: BoxHoldOptions
    let readyDescriptor: Int32?

    func run() async -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        let uid = getuid()
        let directory = BoxHolderPaths.directory(uid: uid)
        let socketPath = BoxHolderPaths.socket(uid: uid, project: options.id)
        guard Self.ownPrivateDirectory(directory) else {
            tellStarter("error: \(directory) is not a private directory of this user")
            return 1
        }
        // One holder per project: the lock beside the disks decides.
        let boxLayout = options.boxLayout
        do {
            try FileManager.default.createDirectory(
                atPath: boxLayout.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            tellStarter("error: cannot create \(boxLayout.directory): \(error)")
            return 1
        }
        let lock = open(boxLayout.lockFile, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else {
            tellStarter("error: cannot open \(boxLayout.lockFile): \(String(cString: strerror(errno)))")
            return 1
        }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            close(lock)
            tellStarter("busy")
            return 0
        }
        defer { close(lock) }
        guard let listener = Self.listen(at: socketPath) else {
            tellStarter("error: cannot listen on \(socketPath): \(String(cString: strerror(errno)))")
            return 1
        }
        defer {
            unlink(socketPath)
            close(listener)
        }

        let done = OneShot()
        let holder = BoxHolder(options: options, done: done)
        holder.activity.onWake { Task { await holder.wake() } }
        let signals = AsyncSignalHandler.create(notify: [SIGTERM, SIGINT, SIGHUP])
        let stream = signals.signals
        let watcher = Task {
            for await number in stream {
                if number == SIGTERM { await holder.endAll() } else { await holder.shutdown() }
                return
            }
        }
        defer { watcher.cancel() }
        let stopped = ListenerStop()
        Thread.detachNewThread {
            Self.acceptLoop(listener: listener, uid: uid, holder: holder, stopped: stopped)
        }
        tellStarter("ready")
        _ = await done.wait()
        stopped.fire()
        return 0
    }

    private func tellStarter(_ line: String) {
        guard let readyDescriptor else {
            if line != "ready" { report(line) }
            return
        }
        _ = writeAll(readyDescriptor, Array("\(line)\n".utf8))
        close(readyDescriptor)
    }

    private static func acceptLoop(listener: Int32, uid: uid_t, holder: BoxHolder, stopped: ListenerStop) {
        while stopped.waitForConnection(listener) {
            let client = accept(listener, nil, nil)
            if client < 0 { continue }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            var peerUID: uid_t = 0
            var peerGID: gid_t = 0
            guard getpeereid(client, &peerUID, &peerGID) == 0, peerUID == uid else {
                close(client)
                continue
            }
            let connection = BoxConnection(fd: client)
            Thread.detachNewThread { connection.readLoop(holder: holder) }
        }
    }

    /// `/tmp/rvbox-<uid>`: created 0700 if missing; otherwise it must be a
    /// real directory (not a link) owned by this user with no group or
    /// other access.
    static func ownPrivateDirectory(_ path: String) -> Bool {
        if mkdir(path, 0o700) != 0, errno != EEXIST { return false }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { return false }
        if info.st_mode & 0o077 != 0 { return chmod(path, 0o700) == 0 }
        return true
    }

    private static func listen(at path: String) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd)
            return nil
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: path.utf8)
            raw[path.utf8.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        // The lock is held: a socket file left here is a dead holder's.
        unlink(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(path, 0o600) == 0, Darwin.listen(fd, 16) == 0 else {
            close(fd)
            unlink(path)
            return nil
        }
        return fd
    }
}

/// The memory log's file (``BoxMemoryLog``): owner-only, appended a line
/// at a time, its newer half kept once it passes ``BoxMemoryLog/maxBytes``.
enum BoxMemoryLogFile {
    static func append(_ line: Data, to path: String) {
        var info = stat()
        if stat(path, &info) == 0, Int(info.st_size) > BoxMemoryLog.maxBytes { trim(path) }
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = writeAll(fd, Array(line))
    }

    private static func trim(_ path: String) {
        guard let data = FileManager.default.contents(atPath: path) else { return }
        let half = data.suffix(BoxMemoryLog.maxBytes / 2)
        // From the first whole line on.
        guard let newline = half.firstIndex(of: 0x0a) else { return }
        try? writeAtomically(String(decoding: half[half.index(after: newline)...], as: UTF8.self), to: path)
    }
}

/// One start's steps and how long each took, for holder.log:
/// `2026-12-23T16:40:31Z start claude: boot 21.4 s, seat 0.0 s, home 18.2 s, exec failed 5.1 s`.
struct BoxStartSteps {
    private let agent: String
    private let began = ContinuousClock.now
    private var last = ContinuousClock.now
    private var marks: [String] = []

    init(agent: String) { self.agent = agent }

    mutating func mark(_ step: String) {
        let now = ContinuousClock.now
        let seconds = Double((now - last).components.attoseconds) / 1e18 + Double((now - last).components.seconds)
        marks.append("\(step) \((seconds * 10).rounded() / 10) s")
        last = now
    }

    var line: String {
        let total = ContinuousClock.now - began
        let seconds = Double(total.components.seconds) + Double(total.components.attoseconds) / 1e18
        return "\(ISO8601DateFormatter().string(from: Date())) start \(agent): " + marks.joined(separator: ", ")
            + " (\((seconds * 10).rounded() / 10) s in the holder)"
    }
}
