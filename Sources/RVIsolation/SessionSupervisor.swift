#if os(macOS) || os(Linux)
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import RVDomain
import RVEgress
import Synchronization
import RVIsolationCore

#if os(macOS)
/// Seatbelt launch: persist the session, spawn into an RV process group,
/// read a handshake byte string that only the in-sandbox wrapper can write,
/// then signal the group and wait until it is empty.
///
/// The child receives no descriptor the file actions did not grant.
/// Those grants are stdin/stdout/stderr for the selected IO mode, the
/// handshake write end on fd 3, and the admission pipes on fds 4 and 5.
/// A pseudo-terminal slave replaces `/dev/null` on 0, 1, and 2. The master
/// stays in RV. `POSIX_SPAWN_SETSID` runs before Seatbelt, so the child is
/// the session leader without a `setsid` allow inside the sandbox.
/// Darwin does not make that slave the controlling terminal from a file
/// action. `rv-pty-claim` reopens the slave, calls `TIOCSCTTY`, and sets
/// the foreground group to its own pid, then execs `sandbox-exec`. The
/// parent reads that group back. A live child whose group is not that pid
/// is killed. The wrapper closes fd 3 before exec. Fds 4 and 5 stay open
/// for the payload.
/// They are pipes RV created. The profile does not gain a socket or network allow.
/// The child stays stopped until its process group is recorded, so a failed
/// registration never executes the agent.
func superviseSeatbelt(
    _ request: IsolatedLaunchRequest,
    host: HookHost?,
    sessionStore: RuntimeSessionStore,
    admission: RuntimeAdmissionConfiguration = .failClosed
) -> Result<IsolatedRunResult, IsolationApplyError> {
    guard request.family == .seatbelt, let profile = request.seatbeltProfile else {
        return .failure(.backendMismatch)
    }
    guard FileManager.default.isExecutableFile(atPath: IsolationBackends.sandboxExecPath) else {
        return .failure(.backendUnavailable)
    }
    guard let workspace = request.containedWorkspacePath,
        let directory = WorkingDirectory(validating: workspace)
    else {
        return .failure(.containedGuaranteesUnsupported)
    }
    guard case .contained = request.plan.mode else {
        return .failure(.profileNotApplicable)
    }
    guard let plannedWorkspace = request.plan.workspace else {
        return .failure(.containedGuaranteesUnsupported)
    }
    switch existingResolvedWorkspacePath(plannedWorkspace) {
    case .failure(let error):
        return .failure(error)
    case .success(let resolved):
        guard resolved == workspace else {
            return .failure(.workspacePathUnresolvable)
        }
    }
    switch rejectWorkspaceInodeAlias(workspace) {
    case .failure(let error):
        return .failure(error)
    case .success:
        break
    }
    if blockingWorkIsCancelled() {
        return .failure(.cancelled)
    }
    // Hand-built profiles that are not the contained compiler output never
    // mount or execute. Provenance rides the profile value, not a text scan.
    guard profile.isContainedCompilerOutput else {
        return .failure(.seatbeltNotEstablished)
    }
    let supervisor: WorkspaceSessionSupervisor
    switch WorkspaceSessionSupervisor.open(directory) {
    case .failure(let error):
        return .failure(WorkspaceSessionFailure.isolation(error))
    case .success(let opened):
        supervisor = opened
    }
    let mounted = supervisor.runSingleRuntime(
        request,
        host: host,
        sessionStore: sessionStore,
        admission: admission
    )
    let teardown = supervisor.finishSingleRuntime(publish: mounted.publish)
    return containedLaunchResult(child: mounted.result, teardown: teardown)
}
#endif

struct MountedSeatbeltOutcome {
    var result: Result<IsolatedRunResult, IsolationApplyError>
    /// Copy the volume back only after the in-sandbox handshake succeeded.
    /// The workspace owner reads this. A child exit does not publish.
    var publish: Bool
}

/// Cooperative stop for one runtime. The watch loop polls it.
///
/// Backed by the same flag type the executor installs, so `request`
/// also arms the one cancel clock at the request instant. The watch
/// thread installs `launchStopFlag`; without it, `spentSinceCancel`
/// and the shared clock read an empty thread dictionary there and
/// teardown silently arms fresh budgets.
final class RuntimeCancellation: Sendable {
    let launchStopFlag = CooperativeLaunchStop.Flag()

    func request() {
        launchStopFlag.cancel()
    }

    var isRequested: Bool {
        launchStopFlag.isSet
    }
}

private final class AdmissionReply: Sendable {
    private let value = Mutex<RuntimeAdmissionDecision?>(nil)

    func store(_ decision: RuntimeAdmissionDecision) {
        value.withLock { $0 = decision }
    }

    func current() -> RuntimeAdmissionDecision? {
        value.withLock { $0 }
    }
}

/// One Seatbelt process after `posix_spawn`. The watch loop owns its lifetime.
final class LiveSeatbeltChild: Sendable {
    let session: RuntimeSession
    let capability: RuntimeCapability
    let pid: pid_t
    let nonce: String
    let admission: RuntimeAdmissionSession
    /// Parent-side descriptors that must not appear in the child.
    private let retainedDescriptors: [Int32]
    let pty: RuntimeTerminal?
    let resources: RuntimeResourceManifest?
    /// Workspace whose micro-VM control placeholders this run holds.
    let placeholderWorkspace: String?
    /// Deadline on the continuous clock, so time asleep counts. The
    /// watch kills the group here, the way a cancel does;
    /// `rv-pty-claim`'s watchdog backs it up if this host dies.
    let deadline: ContinuousClock.Instant?
    /// The deadline's length in seconds, as this host resolved it.
    let timeoutSeconds: UInt64?
    /// A box seat's `rv-microvm`: the box holder it may start is spared
    /// when this run ends (``BoxHolderSpare``). Nil for every other run.
    let boxHolderHelper: String?
    /// Whether the leader is a cage's helper, which ends what it started
    /// and says so (``AgentCageEnd``).
    var endsItself: Bool { session.backend == .landlock }
    private let leftSomething = Mutex(false)
    private let timedOut = Mutex(false)
    private let handshakeIO = Mutex<HandshakeIO>(HandshakeIO())

    private struct HandshakeIO: Sendable {
        var read: Int32 = -1
        /// Nonce bytes already read while proving a dead leader. The watch
        /// must still see them; a pipe read is consuming.
        var preface = Data()
    }

    var handshakeRead: Int32 {
        get { handshakeIO.withLock { $0.read } }
        set { handshakeIO.withLock { $0.read = newValue } }
    }

    var handshakePreface: Data {
        get { handshakeIO.withLock { $0.preface } }
        set { handshakeIO.withLock { $0.preface = newValue } }
    }
    private let established = Mutex(false)
    private let watchStarted = Mutex(false)
    private let terminal = Mutex<IsolationApplyError?>(nil)
    private struct PendingFrame: Sendable {
        var frame: RuntimeActionFrame
        var reply: AdmissionReply
    }
    /// Legacy routing state: the pending slot and the watch-finished flag
    /// under one lock, so the seam decides pending-vs-direct atomically.
    private struct LegacyRouting: Sendable {
        var pending: PendingFrame?
        var watchFinished = false
    }
    private let legacyRouting = Mutex(LegacyRouting())

    init(
        session: RuntimeSession,
        capability: RuntimeCapability,
        pid: pid_t,
        nonce: String,
        admission: RuntimeAdmissionSession,
        parentDescriptors: [Int32],
        handshakeRead: Int32,
        terminal: RuntimeTerminal?,
        resources: RuntimeResourceManifest?,
        placeholderWorkspace: String? = nil,
        timeoutSeconds: UInt64? = nil,
        boxHolderHelper: String? = nil
    ) {
        self.timeoutSeconds = timeoutSeconds
        self.boxHolderHelper = boxHolderHelper
        self.deadline = timeoutSeconds.map { ContinuousClock.now + .seconds(Int64($0)) }
        self.session = session
        self.capability = capability
        self.pid = pid
        self.nonce = nonce
        self.admission = admission
        self.retainedDescriptors = parentDescriptors
        self.pty = terminal
        self.resources = resources
        self.placeholderWorkspace = placeholderWorkspace
        self.handshakeRead = handshakeRead
    }

    /// Descriptors RV still holds. The PTY master is included only while it
    /// is open, so a reused descriptor number is not reported after close.
    var parentDescriptors: [Int32] {
        var values = retainedDescriptors
        if let fd = pty?.masterFD, fd >= 0 {
            values.append(fd)
        }
        return values
    }

    var isEstablished: Bool { established.withLock { $0 } }

    /// The watch stopped this runtime at its deadline.
    var didTimeOut: Bool { timedOut.withLock { $0 } }

    func markTimedOut() {
        timedOut.withLock { $0 = true }
    }

    /// A run in the lighter box ended without its helper saying that nothing
    /// of it is left. What it left could still write in the box's copy.
    var mayHaveLeftSomething: Bool { leftSomething.withLock { $0 } }

    func markLeftSomething() {
        leftSomething.withLock { $0 = true }
    }

    /// Stops it from another thread than its watch, which finds it over and
    /// collects it.
    func stop() {
        if endsItself {
            _ = kill(pid, SIGTERM)
        } else {
            _ = stopOwnedSession(leader: pid, reap: false)
        }
    }

    /// Ends it, waits, and collects it: a start that failed.
    func end(budget: TimeInterval = DiskImageCancelBudget.sessionDeathWait) -> Bool {
        if endsItself { AgentCageEnd.ask(pid, limit: AgentCageEnd.limit) }
        terminateSession(pgid: pid, also: [pid])
        return waitUntilSessionIsDead(pgid: pid, also: [pid], budget: budget)
    }

    /// The deadline that stopped this runtime, nil for any other end.
    var timedOutAfter: UInt64? { didTimeOut ? timeoutSeconds : nil }

    /// The lifecycle `endReason` for this runtime, nil for an ordinary end.
    var endReason: String? { didTimeOut ? "timeout" : nil }

    func markEstablished() {
        established.withLock { $0 = true }
    }

    func markWatchStarted() {
        watchStarted.withLock { $0 = true }
    }

    func recordTerminal(_ error: IsolationApplyError?) {
        terminal.withLock { $0 = error }
    }

    /// Takes the handshake fd exactly once, so concurrent teardown paths
    /// cannot close the same descriptor twice.
    func takeHandshakeRead() -> Int32 {
        handshakeIO.withLock { io in
            let fd = io.read
            io.read = -1
            return fd
        }
    }

    var terminalError: IsolationApplyError? {
        terminal.withLock { $0 }
    }

    var isWatchFinished: Bool { legacyRouting.withLock { $0.watchFinished } }

    /// Route one frame into the session's legacy door. While the watch
    /// runs, the frame parks for its drain; after the watch finishes,
    /// admission runs here on the caller's thread. The module decides
    /// under its one lock, so callers never read the flag and guess.
    /// While the watch runs, returns nil if a frame is already waiting
    /// or the watch does not answer. Sensitive mediation needs its own door.
    func submitLegacy(_ frame: RuntimeActionFrame) -> RuntimeAdmissionDecision? {
        let reply = AdmissionReply()
        enum Route {
            case direct
            case busy
            case posted
        }
        let route = legacyRouting.withLock { routing -> Route in
            if routing.watchFinished { return .direct }
            guard routing.pending == nil else { return .busy }
            routing.pending = PendingFrame(frame: frame, reply: reply)
            return .posted
        }
        switch route {
        case .direct:
            return admission.submitLegacy(.success(frame))
        case .busy:
            return nil
        case .posted:
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                if let decision = reply.current() { return decision }
                // The watch finished while this frame was parked: no
                // drain is coming, so claim the slot back under the lock
                // and run direct on this thread. If a drain already took
                // the frame, the reply is on its way and waiting stands.
                let stranded = legacyRouting.withLock { routing -> Bool in
                    guard routing.watchFinished, routing.pending?.reply === reply else {
                        return false
                    }
                    routing.pending = nil
                    return true
                }
                if stranded {
                    return admission.submitLegacy(.success(frame))
                }
                usleep(5_000)
            }
            return nil
        }
    }

    /// Called only from the watch thread.
    func drainPending() {
        let job = legacyRouting.withLock { routing -> PendingFrame? in
            defer { routing.pending = nil }
            return routing.pending
        }
        guard let job else { return }
        job.reply.store(admission.submitLegacy(.success(job.frame)))
    }

    /// Set by the watch path after its last drain. A frame parked in
    /// that instant is claimed back by its waiting caller, which runs
    /// it direct; every later submit takes the direct route instead of
    /// parking into a drain that will never come.
    func markWatchFinished() {
        legacyRouting.withLock { $0.watchFinished = true }
    }

    deinit {
        abandonIfUnwatched()
        pty?.shutdownMaster()
    }

    /// The watch never started. Signal the group and drop parent descriptors.
    /// A second call is a no-op so `deinit` can run after an early failure.
    func abandonIfUnwatched() {
        let started = watchStarted.withLock { value -> Bool in
            if value { return true }
            value = true
            return false
        }
        guard started == false else { return }
        let fd = takeHandshakeRead()
        if fd >= 0 {
            close(fd)
        }
        admission.finish()
        _ = end()
        pty?.shutdownMaster()
    }
}

func spawnSeatbeltProcess(
    _ spec: LaunchSpec,
    bindings: LaunchBindings,
    boundary: any WorkspaceBoundary,
    started: RuntimeSession,
    admission: RuntimeAdmissionConfiguration
) -> Result<LiveSeatbeltChild, IsolationApplyError> {
    func attempt() -> Result<LiveSeatbeltChild, IsolationApplyError> {
        spawnSeatbeltProcessBody(
            spec, bindings: bindings, boundary: boundary, started: started, admission: admission
        )
    }
    let first = attempt()
    guard case .failure(.processSpawnFailed) = first else { return first }
    if blockingWorkIsCancelled() { return first }
    // One retry: pipe/fork pressure under parallel load fails a spawn a
    // few times per suite run, and the next attempt succeeds. The attempt
    // closes every descriptor it opened, so the retry starts clean, and
    // deterministic failures fail twice with the same error.
    usleep(100_000)
    if blockingWorkIsCancelled() { return first }
    return attempt()
}

/// Map a request-scoped launch fault to the PTY-open stage it fails.
/// Non-PTY faults fail at their own gates, not here.
func terminalOpenFault(for fault: RuntimeSpawnFault?) -> TerminalOpenFault? {
    switch fault {
    case .openpt:
        return .master
    case .grant:
        return .grant
    case .unlock:
        return .unlock
    case .slave:
        return .slaveOpen
    case .spawn, .register, .rlimit, .missingHelper, nil:
        return nil
    }
}

func spawnSeatbeltProcessBody(
    _ spec: LaunchSpec,
    bindings: LaunchBindings,
    boundary: any WorkspaceBoundary,
    started: RuntimeSession,
    admission: RuntimeAdmissionConfiguration
) -> Result<LiveSeatbeltChild, IsolationApplyError> {
    let request = spec.request
    let workspace = spec.workspacePath
    // Provenance rides the profile value, not a text scan (same gate as
    // `superviseSeatbelt` above).
    if let profile = spec.seatbeltProfile, profile.isContainedCompilerOutput == false {
        return .failure(.seatbeltNotEstablished)
    }
    guard boundary.remainsEstablished() else {
        return .failure(.workspaceInodeBoundaryFailed)
    }

    var admissionPipes = RuntimeAdmissionPipes()
    guard admissionPipes.open() else {
        return .failure(.processSpawnFailed)
    }
    defer { admissionPipes.closeRemaining() }
    var admissionSession: RuntimeAdmissionSession?
    defer { admissionSession?.finish() }

    let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    var pipeFDs: [Int32] = [-1, -1]
    let pipeResult = pipeFDs.withUnsafeMutableBufferPointer { buffer -> Int32 in
        guard let base = buffer.baseAddress else { return -1 }
        return pipe(base)
    }
    guard pipeResult == 0 else {
        return .failure(.processSpawnFailed)
    }
    var readEnd = pipeFDs[0]
    var writeEnd = pipeFDs[1]
    defer {
        if readEnd >= 0 { close(readEnd) }
        if writeEnd >= 0 { close(writeEnd) }
    }
    guard fcntl(readEnd, F_SETFD, FD_CLOEXEC) >= 0,
        fcntl(writeEnd, F_SETFD, FD_CLOEXEC) >= 0
    else {
        return .failure(.processSpawnFailed)
    }
    // Clear of the numbers the child gets, so none is overwritten before it is given.
    guard relocateDescriptor(&readEnd, above: 16), relocateDescriptor(&writeEnd, above: 16) else {
        return .failure(.processSpawnFailed)
    }

    let terminal: RuntimeTerminal?
    switch request.io {
    case .discard, .inherit:
        terminal = nil
    case .pseudoTerminal(let rows, let columns):
        // A VM's guest has a terminal of its own behind this one. In the
        // lighter box this is the one the agent and its shell are on.
        var ordinary = false
        if case .agentCage = spec.wall { ordinary = true }
        guard
            let opened = RuntimeTerminal.open(
                rows: rows,
                columns: columns,
                ordinary: ordinary,
                openFault: terminalOpenFault(for: request.spawnFault)
            )
        else {
            return .failure(.processSpawnFailed)
        }
        terminal = opened
    }
    var handedOff = false
    defer {
        if handedOff == false {
            terminal?.shutdownMaster()
        }
    }
    guard boundary.remainsEstablished() else {
        return .failure(.workspaceInodeBoundaryFailed)
    }

    let spawnPath: String
    let arguments: [String]
    let environment: [String]
    var directory = workspace
    let productive: ProductiveWorkspaceResolution?
    // Placeholders for missing control paths are held from here until the
    // watch sees the session dead (`watchSeatbeltProcess`).
    var placeholdersHeld = false
    defer { if placeholdersHeld { MicroVMControlPlaceholders.shared.release(workspace: workspace) } }
    var boxHolderHelper: String?
    switch spec.wall {
    case .microVM(let microVM):
        // The guest sees only the shared workspace: no host staging, no
        // agent homes, no host cage environment. Guest values ride
        // rv-microvm's environment and are forwarded by name.
        let guestKind = microVM.options.guest
        guard let helper = bindings.helper ?? MicroVMHelper.locate(workspace: workspace, guest: guestKind) else {
            return .failure(.lifetimeBoundaryFailed)
        }
        let seat = microVMBoxSeat(profile: microVM, command: request.command)
        if let refusal = MicroVMHelper.refusal(isBoxSeat: seat != nil) { return .failure(refusal) }
        let claim: (path: String, slave: String)?
        #if os(macOS)
        if let terminal {
            guard let path = resolvedPtyClaimPath(workspace: workspace) else {
                return .failure(.lifetimeBoundaryFailed)
            }
            claim = (path, terminal.slavePath)
        } else {
            claim = nil
        }
        #else
        // The terminal is the helper's own before it runs (`SupervisedStart`).
        claim = nil
        #endif
        let hostEnvironment = ProcessInfo.processInfo.environment
        guard let home = hostEnvironment["HOME"], home.hasPrefix("/") else {
            return .failure(.lifetimeBoundaryFailed)
        }
        let guest = microVMRuntimeEnvironment(
            hostEnvironment: hostEnvironment,
            resources: request.resources,
            egressProxyPort: bindings.egressPort,
            egressProxyCredential: bindings.egressCredential,
            keychain: bindings.keychain
        )
        let stateRoot = MicroVMHelper.stateRoot(session: bindings.configuration, home: home, guest: guestKind)
        // No placeholders for a macOS guest (Seatbelt inside) or a box seat
        // (a copy: stubs would fake a `.git`; the way home guards it).
        if guestKind == .linux, seat == nil {
            if case .failure(let error) = MicroVMControlPlaceholders.shared.acquire(workspace: workspace) {
                return .failure(error)
            }
            placeholdersHeld = true
        }
        // An agent in the box VM: the box home the cage stages (settings, the
        // login's stand-in, git), for the guest home to take at its start.
        var homeStage: String?, mcpBridge: BoxMCPBridge.Endpoint?
        if let seat {
            boxHolderHelper = helper
            let layout = BoxProjectVMLayout(stateRoot: stateRoot, project: seat.id)
            BoxVMHomecoming.recordCopy(layout: layout, boxRoot: boundary.boxRoot)
            if seat.agent != boxCommandSeat, let agent = BoxAgentLaunchStaging.agent(
                executable: request.command.executable, arguments: request.command.arguments) {
                (homeStage, mcpBridge) = BoxAgentLaunchStaging.stageBoxSeat(
                    agent: agent, lease: bindings.keychain, layout: layout, workspace: workspace, hostHome: home,
                    egressPort: bindings.egressPort, gatewayPort: bindings.gatewayPort)
            }
        }
        let relayPorts = [bindings.egressPort, bindings.gatewayPort, mcpBridge?.port].compactMap { $0 }
        let command = microVMSpawnCommand(
            helper: helper,
            claim: claim,
            profile: microVM,
            stateRoot: stateRoot,
            relayPorts: Array(Set(relayPorts)).sorted(),
            forwardedNames: guest.forwardedNames,
            nonce: nonce,
            command: BoxMCPBridge.command(request.command, configPath: homeStage.flatMap(BoxClaudeMCPConfig.guestPath(token:))),
            homeStage: homeStage,
            gatewayPort: bindings.gatewayPort,
            addons: guestKind == .linux ? BoxAddons.wanted(project: boundary.boxRoot) : [],
            source: boundary.boxRoot == workspace ? nil : boundary.boxRoot
        )
        spawnPath = command.path
        arguments = command.arguments
        environment = microVMHelperEnvironment(guest.environment, profile: microVM)
        productive = nil
    #if os(macOS)
    case .seatbelt(let profile, let limits):
        let seatbelt = seatbeltSpawnSetup(
            spec, profile: profile, limits: limits, bindings: bindings, terminal: terminal, nonce: nonce
        )
        switch seatbelt {
        case .failure(let error):
            return .failure(error)
        case .success(let setup):
            spawnPath = setup.path
            arguments = setup.arguments
            environment = setup.environment
            productive = setup.productive
        }
    case .agentCage:
        return .failure(.backendUnavailable)
    #else
    case .seatbelt:
        return .failure(.backendUnavailable)
    case .agentCage(let cage, _):
        switch AgentCageStart.make(spec, cage: cage, bindings: bindings, copy: boundary.boxRoot, nonce: nonce) {
        case .failure(let error):
            request.resources?.removeReportingFailure()
            return .failure(error)
        case .success(let start):
            spawnPath = start.path
            arguments = start.arguments
            environment = start.environment
            directory = start.directory
            productive = nil
        }
    #endif
    }
    var resourceStageHandedOff = false
    defer { if !resourceStageHandedOff { request.resources?.removeReportingFailure() } }
    // Request-scoped: a global flag here would fail parallel sibling
    // launches that share this process.
    if request.spawnFault == .spawn {
        return .failure(.processSpawnFailed)
    }

    let start = SupervisedStart(
        path: spawnPath, arguments: arguments, environment: environment, directory: directory,
        io: request.io, terminalPath: terminal?.slavePath,
        handshake: (read: readEnd, write: writeEnd), admission: admissionPipes)
    // Redemption cwd verification, immediately before the start: the
    // live workspace must still be the retained identity. No observable
    // side effect sits between this check and the spawn, so a swap here
    // must win blind at microsecond precision — and must also win the
    // post-spawn check below to survive.
    let pid: pid_t
    switch start.run(ifStill: {
        guard let cwdVerification = spec.cwdVerification else { return true }
        return verifyLiveCwdIdentity(
            policyWorkspacePath: cwdVerification.policyWorkspacePath,
            expected: cwdVerification.expected)
    }) {
    case .failure(let error):
        return .failure(error)
    case .success(let started):
        pid = started
    }
    #if os(Linux)
    if case .agentCage(_, let limits) = spec.wall, AgentCageStart.limit(pid, to: limits) == false {
        terminateSession(pgid: pid, also: [pid])
        _ = waitUntilSessionIsDead(pgid: pid, also: [pid])
        return .failure(.lifetimeBoundaryFailed)
    }
    #endif
    close(writeEnd)
    writeEnd = -1
    close(admissionPipes.requestWrite)
    admissionPipes.requestWrite = -1
    close(admissionPipes.responseRead)
    admissionPipes.responseRead = -1
    // The child is stopped: it has chdir'd but its image never ran. Re-verify
    // the cwd before it resumes: a swap that landed between the pre-spawn
    // check and the chdir and is still in place fails here, and the
    // never-started child is reaped without effects. Only a swap-in and
    // swap-back both landing inside this blind microsecond sandwich can
    // pass — the residual this path-based chdir cannot close without an
    // FD-pinned spawn, which remains future hardening work.
    if let cwdVerification = spec.cwdVerification,
        verifyLiveCwdIdentity(
            policyWorkspacePath: cwdVerification.policyWorkspacePath,
            expected: cwdVerification.expected
        ) == false {
        terminateSession(pgid: pid, also: [pid])
        _ = waitUntilSessionIsDead(pgid: pid, also: [pid])
        return .failure(.workspaceInodeBoundaryFailed)
    }
    // The wait loop polls this fd. A blocking read would ignore cancellation
    // until the child writes or exits, so a failed flag change cannot continue.
    let flagsNow = fcntl(readEnd, F_GETFL)
    let admissionFlags = fcntl(admissionPipes.requestRead, F_GETFL)
    guard flagsNow >= 0, fcntl(readEnd, F_SETFL, flagsNow | O_NONBLOCK) >= 0,
        admissionFlags >= 0,
        fcntl(admissionPipes.requestRead, F_SETFL, admissionFlags | O_NONBLOCK) >= 0
    else {
        terminateSession(pgid: pid, also: [pid])
        _ = waitUntilSessionIsDead(pgid: pid, also: [pid])
        return .failure(.lifetimeBoundaryFailed)
    }

    let pgid = getpgid(pid)
    if pgid != pid {
        let alreadyExited = pgid == -1 && errno == ESRCH
        if alreadyExited == false {
            terminateSession(pgid: pid, also: [pid])
            _ = waitUntilSessionIsDead(pgid: pid, also: [pid])
            return .failure(.lifetimeBoundaryFailed)
        }
    }
    // The image is still stopped. Recording the process group happens before
    // SIGCONT. The claim helper cannot install the controlling terminal until
    // that resume, so the foreground proof runs there, not here.

    let capability = RuntimeCapability()
    let parentRead = admissionPipes.requestRead
    let parentWrite = admissionPipes.responseWrite
    let running = started.withChild(pid: pid)
    let admitted = RuntimeAdmissionSession(
        binding: RuntimeChannelBinding(session: running, capability: capability),
        configuration: admission,
        launch: AdmittedLaunchContext(
            plan: compileContainedPlan(
                workspace: request.plan.workspace ?? running.workspace,
                repositoryRoot: request.plan.repositoryRoot
            ),
            profileSource: spec.seatbeltProfile?.source ?? "",
            profileIsContainedCompilerOutput: spec.seatbeltProfile?.isContainedCompilerOutput ?? false,
            workspacePath: workspace,
            sessionLeader: pid,
            egressProxyPort: bindings.egressPort,
            productive: productive,
            processLimits: spec.limits.withoutDeadline
        ),
        requestRead: parentRead,
        responseWrite: parentWrite
    )
    admissionPipes.requestRead = -1
    admissionPipes.responseWrite = -1
    admissionSession = nil
    admitted.sendGrant()
    let ownedRead = readEnd
    readEnd = -1
    let child = LiveSeatbeltChild(
        session: running,
        capability: capability,
        pid: pid,
        nonce: nonce,
        admission: admitted,
        parentDescriptors: [ownedRead, parentRead, parentWrite],
        handshakeRead: ownedRead,
        terminal: terminal,
        resources: request.resources,
        placeholderWorkspace: placeholdersHeld ? workspace : nil,
        timeoutSeconds: spec.limits.timeoutSeconds,
        boxHolderHelper: boxHolderHelper
    )
    handedOff = true
    resourceStageHandedOff = true
    placeholdersHeld = false
    return .success(child)
}

#if os(macOS)
private struct SeatbeltSpawnSetup {
    let path: String
    let arguments: [String]
    let environment: [String]
    let productive: ProductiveWorkspaceResolution
}

/// Seatbelt argv, resource staging, agent homes and cage environment for
/// one spawn. On failure nothing stays staged.
private func seatbeltSpawnSetup(
    _ spec: LaunchSpec,
    profile: SealedSeatbeltProfile,
    limits: CageProcessLimits,
    bindings: LaunchBindings,
    terminal: RuntimeTerminal?,
    nonce: String
) -> Result<SeatbeltSpawnSetup, IsolationApplyError> {
    let request = spec.request
    let workspace = profile.workspacePath
    // Missing helper fails closed. Do not spawn sandbox-exec directly: the
    // helper is where the leader gets its resource limits (posix_spawn
    // cannot set rlimits) and its deadline watchdog, and for a PTY the
    // parent cannot install the controlling terminal from outside the
    // child's session; a live unclaimed group is the boundary failure.
    let handshakeScript = spawnHandshakeScript
    guard request.spawnFault != .missingHelper, let claim = resolvedPtyClaimPath(workspace: workspace) else {
        return .failure(.lifetimeBoundaryFailed)
    }
    // Limit options, then the slave ("-" without a terminal; the helper
    // reopens a slave after SETSID), then the payload, so sandbox-exec
    // still sees its own path as argv[0].
    let spawnPath = claim
    var arguments = [claim]
    arguments.append(contentsOf: limits.helperArguments(injectFailure: request.spawnFault == .rlimit))
    arguments.append(terminal?.slavePath ?? "-")
    arguments.append(IsolationBackends.sandboxExecPath)
    arguments.append(contentsOf: [
        "-p",
        profile.source,
        "/bin/sh",
        "-c",
        handshakeScript,
        "rv-seatbelt",
        nonce,
        request.command.executable,
    ])
    arguments.append(contentsOf: request.command.arguments)
    // Step 8 (F2): only the definition-derived staging tag selects
    // credentials. `host` is routing/metadata and never falls back into
    // selection — a nil tag stages unfiltered entries only.
    let agentName = spec.stagingAgent?.rawValue
    if let resources = request.resources {
        switch resources.stage(forAgent: agentName) {
        case .success:
            break
        case .failure(let staging):
            return .failure(.resourceStagingFailed(staging.detail))
        }
        // Claude, Codex or Antigravity in the box: their settings, the
        // login's stand-in files and git, from the lease's placeholders.
        if let agent = BoxAgentLaunchStaging.agent(
            executable: request.command.executable, arguments: request.command.arguments)
        {
            BoxAgentLaunchStaging.stage(
                agent: agent, lease: bindings.keychain, boxHome: resources.privateHome, workspace: workspace,
                projectPathInBox: workspace)
        }
    } else if case .pseudoTerminal = request.io {
        // Profile-less PTY shells point TMPDIR at the workspace-local cage
        // dir. Best-effort like the pre-profile staging: the shell reports
        // its own failure if the directory cannot be created.
        try? FileManager.default.createDirectory(
            atPath: "\(workspace)/\(ContainedCagePaths.tmpSubpath)",
            withIntermediateDirectories: true
        )
    }
    let agentBin = request.legacyAgentIntegration ? AgentBin.installedDirectory() : nil
    let productive =
        request.productive
        ?? resolveProductiveWorkspace(
            workspacePath: workspace,
            agentBin: agentBin,
            credentialDelivery: request.credentialDelivery
        )
    if request.legacyAgentIntegration, case .pseudoTerminal = request.io {
        // Stage into the RV-managed home; the degraded workspace home
        // keeps staging working when no managed home exists. Credential
        // symlinks additionally require explicit opt-in on the request.
        stageAgentHomes(
            cageHome: productive.developerHome?.home ?? workspace,
            credentialDelivery: request.credentialDelivery
        )
    }
    // A retained prepared environment bypasses recomputation entirely:
    // dispatch executes exactly what preparation froze, byte for byte —
    // except the proxy binding, which never freezes: preparation mints
    // no runtime, so it mints no proxy either, and the live per-runtime
    // port (plus credential) is substituted at dispatch instead
    // (`restampEgressProxyVariables`, GUD-2-6). Nil preserves the legacy
    // behavior of resolving live at spawn.
    let environment: [String]
    if let frozen = spec.retained?.environment {
        environment = restampEgressProxyVariables(
            frozen, port: bindings.egressPort, credential: bindings.egressCredential
        )
    } else {
        environment = containedRuntimeEnvironment(
            workspace: workspace,
            io: request.io,
            agentBin: agentBin,
            resources: request.resources,
            egressProxyPort: bindings.egressPort,
            egressProxyCredential: bindings.egressCredential,
            keychain: bindings.keychain,
            productive: productive,
            credentialDelivery: request.credentialDelivery
        )
    }
    return .success(SeatbeltSpawnSetup(
        path: spawnPath,
        arguments: arguments,
        environment: environment,
        productive: productive
    ))
}
#endif

/// Workspace-local fallback for a PTY launch with no resource profile.
/// Staged launches use the manifest's private tmp; one-shot launches keep
/// the byte-identical workspace TMPDIR. Without this, profile-less shells
/// would scatter temp files across the workspace root.
enum ContainedCagePaths {
    static let tmpSubpath = ".rv-cage/tmp"
}

/// Cage environment for one spawn: the projected host environment plus
/// runtime-owned values.
///
/// The defaults are effectful: a nil host reads the live process
/// environment, and a nil productive re-resolves the workspace (live
/// probes plus idempotent `ensure`, and possibly a `git` spawn for
/// commit-identity seeding). The spawn path passes prepare-time facts
/// explicitly so each launch resolves once.
func containedRuntimeEnvironment(
    workspace: String,
    io: IsolatedIO,
    agentBin: String? = nil,
    resources: RuntimeResourceManifest? = nil,
    egressProxyPort: Int? = nil,
    egressProxyCredential: EgressProxyCredential? = nil,
    hostEnvironment: [String: String]? = nil,
    keychain: [(name: String, value: String)] = [],
    productive: ProductiveWorkspaceResolution? = nil,
    probe: ContainedPATHProbe = .live,
    credentialDelivery: ContainedCredentialDelivery = .closed
) -> [String] {
    let host = hostEnvironment ?? ProcessInfo.processInfo.environment
    let context =
        productive
        ?? resolveProductiveWorkspace(
            workspacePath: workspace,
            hostEnvironment: host,
            agentBin: agentBin,
            probe: probe,
            credentialDelivery: credentialDelivery
        )
    let cageHome = context.developerHome?.home ?? workspace
    let cageTmp = context.developerHome.map { $0.tmp + "/" } ?? workspace
    // Projected host context first. Runtime-managed names never appear
    // here, so the owned values appended below cannot collide.
    var values = ContainedEnvironmentPolicy.project(host: host)
    values.append(("PATH", context.pathValue))
    if values.allSatisfy({ $0.0 != "LANG" }) {
        values.append(("LANG", "C"))
    }
    if values.allSatisfy({ $0.0 != "LC_ALL" }) {
        values.append(("LC_ALL", "C"))
    }
    values.append(("HOME", cageHome))
    values.append(("TMPDIR", cageTmp))
    values.append(("TEMP", cageTmp))
    values.append(("TMP", cageTmp))
    if let developerHome = context.developerHome {
        values.append(("XDG_CACHE_HOME", developerHome.cache))
        values.append(("XDG_CONFIG_HOME", "\(cageHome)/.config"))
        values.append(("XDG_DATA_HOME", "\(cageHome)/.local/share"))
        values.append(("XDG_STATE_HOME", "\(cageHome)/.local/state"))
        // SwiftPM honors this override for manifest and target module
        // caches. Without it the compiler writes to the confstr user
        // cache directory, which no sandbox can redirect and which must
        // stay unshared with the host.
        values.removeAll { $0.0 == "SWIFTPM_MODULECACHE_OVERRIDE" }
        values.append(("SWIFTPM_MODULECACHE_OVERRIDE", "\(developerHome.cache)/swift-modulecache"))
    }
    values.append(("PWD", workspace))
    if let candidate = host["SHELL"], isUsableAbsolutePath(candidate),
        probe.isExecutable(candidate)
    {
        values.append(("SHELL", candidate))
    } else {
        values.append(("SHELL", "/bin/zsh"))
    }
    // One entry per name: the projection may carry host values the runtime
    // overrides below.
    values.removeAll { $0.0 == "TERM" || $0.0 == "CLICOLOR" }
    switch io {
    case .pseudoTerminal:
        values.append(("TERM", TerminalStreamLimits.supportedTerm))
        // The sandbox cannot see user dotfiles, so interactive shells
        // start bare. Standard color output only; zsh ignores an inherited
        // PS1, so the prompt stays its default unless the user creates a
        // cage-home .zshrc.
        values.append(("CLICOLOR", "1"))
    case .discard, .inherit:
        if let term = host["TERM"], term.isEmpty == false,
            ContainedEnvironmentPolicy.isSaneValue(term)
        {
            values.append(("TERM", term))
        }
    }
    if agentBin != nil {
        // The cage cannot manage host services or rewrite installs, so
        // agent self-update and service-ensure steps stay off.
        let owned: Set<String> = [
            "OCX_SHIM_BYPASS", "MUSE_NO_AUTO_UPDATE", "DISABLE_AUTOUPDATER",
        ]
        values.removeAll { owned.contains($0.0) }
        values.append(("OCX_SHIM_BYPASS", "1"))
        values.append(("MUSE_NO_AUTO_UPDATE", "1"))
        values.append(("DISABLE_AUTOUPDATER", "1"))
        // F2 default closed: host API keys stay stripped unless the
        // operator explicitly opts legacy keys in. Gateway routing needs
        // no re-injection: no gatewayPassthrough name matches a denied
        // token, infix, prefix, or exact rule, so the projection above is
        // its single delivery path — a second, weaker check can no longer
        // smuggle through a value the projection refused.
        if credentialDelivery.legacyAPIKeys {
            for name in AgentHomeStaging.apiKeyPassthrough {
                if let value = host[name],
                    ContainedEnvironmentPolicy.isSaneValue(value)
                {
                    values.append((name, value))
                }
            }
        }
        // Public constant, never a live key: gateway-routed runs work with
        // no host key configured, and direct-endpoint runs with it fail
        // closed at the provider (401), same as having no key.
        if values.allSatisfy({ $0.0 != "ANTHROPIC_API_KEY" }) {
            values.append(("ANTHROPIC_API_KEY", AgentHomeStaging.anthropicGatewayPlaceholder))
        }
    }
    // Per-runtime proxy binding (CON-2-3, PAT-2-5): this runtime's
    // loopback port, plus its supervisor-minted credential as URL
    // userinfo when one was minted. Omitted on a bad or nil port: without
    // a proxy the cage has no route out at all (fail closed).
    if let port = egressProxyPort, (1...65535).contains(port) {
        let proxy = egressProxyURL(port: port, credential: egressProxyCredential)
        values.append(("HTTPS_PROXY", proxy))
        values.append(("HTTP_PROXY", proxy))
        values.append(("https_proxy", proxy))
        values.append(("http_proxy", proxy))
        // Loopback bypasses the proxy when the client honors it (the
        // seatbelt rule admits it directly); the proxy also relays
        // loopback absolute-URI requests for clients that do not.
        values.append(("NO_PROXY", "localhost,127.0.0.1,::1"))
        values.append(("no_proxy", "localhost,127.0.0.1,::1"))
    }
    return addingKeychainEnvironment(
        addingResourceEnvironment(
            values,
            workspace: workspace,
            io: io,
            resources: resources,
            hostEnvironment: hostEnvironment
        ),
        keychain: keychain
    ).map { "\($0.0)=\($0.1)" }
}

/// Per-runtime proxy URL for one cage environment: the runtime's
/// loopback port plus, when the supervisor minted one for this runtime,
/// the credential as URL userinfo. Stock HTTP clients send `*_PROXY`
/// userinfo as Basic `Proxy-Authorization`, which the credentialed proxy
/// authenticates against that runtime's grant alone
/// (`EgressProxy.proxyCredentialToken`); a sibling runtime holds a
/// different token and is judged against its own grant. This is
/// credential separation, not secrecy: the token rides the process
/// environment, and the production (coarse sysctl-read) profile lets a
/// same-uid sibling read it via KERN_PROCARGS2. Today every grant is
/// the same `.publicHTTPS` policy, so harvesting a token grants no
/// wider egress — but per-runtime policy differentiation must not ship
/// until the per-MIB/pidinfo posture (or a dedicated uid) makes the
/// token unreadable across cages. A missing or non-userinfo-safe
/// credential stamps the port-only shape instead: open-mode proxies keep
/// working unchanged, while credentialed proxies answer 407
/// (`denied-credential`, fail closed) rather than admitting.
func egressProxyURL(port: Int, credential: EgressProxyCredential?) -> String {
    guard let raw = credential?.rawValue, isEmbeddableProxyCredential(raw) else {
        return "http://127.0.0.1:\(port)"
    }
    return "http://\(raw):\(EgressProxyCredential.urlPassword)@127.0.0.1:\(port)"
}

/// Tokens safe to embed as proxy-URL userinfo verbatim: non-empty,
/// short, RFC 3986 unreserved characters only. Minted credentials are
/// lowercase hex and always pass. Anything else — notably `@`, `/`,
/// `:`, `?`, `#`, `%`, whitespace, or non-ASCII — would rewrite the URL
/// authority or smuggle a second field, so it falls back to the
/// port-only shape instead of percent-encoding: there is no decode gap
/// because the proxy compares the exact presented token.
private func isEmbeddableProxyCredential(_ raw: String) -> Bool {
    guard raw.isEmpty == false, raw.utf8.count <= 256 else { return false }
    return raw.allSatisfy { character in
        guard let ascii = character.asciiValue else { return false }
        return ascii.isEmbeddableProxyCredentialByte
    }
}

private extension UInt8 {
    var isEmbeddableProxyCredentialByte: Bool {
        switch self {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F, 0x7E:
            return true
        default:
            return false
        }
    }
}

/// GUD-2-6 re-stamp rule: substitute the live per-runtime proxy binding
/// into a retained (frozen) environment at dispatch.
///
/// Preparation freezes with no proxy (`egressProxyPort: nil`: no
/// runtime exists yet, so no proxy is minted), and dispatch executes
/// what preparation froze — except the proxy binding, which belongs to
/// the live runtime, not the frozen bytes. Rotation mid-preparation is
/// safe by construction: frozen proxy entries (a stale port, a stale
/// credential, a future prepare change) are stripped and the live
/// values stamped. A nil or invalid port stamps nothing: without a
/// proxy the cage has no route out at all (fail closed). Non-proxy
/// entries pass through byte for byte, in order.
func restampEgressProxyVariables(
    _ frozen: [String],
    port: Int?,
    credential: EgressProxyCredential? = nil
) -> [String] {
    var kept = frozen.filter { entry in
        guard let mark = entry.firstIndex(of: "=") else { return true }
        return restampedProxyNames.contains(String(entry[..<mark]).uppercased()) == false
    }
    guard let port, (1...65535).contains(port) else { return kept }
    let proxy = egressProxyURL(port: port, credential: credential)
    kept.append("HTTPS_PROXY=\(proxy)")
    kept.append("HTTP_PROXY=\(proxy)")
    kept.append("https_proxy=\(proxy)")
    kept.append("http_proxy=\(proxy)")
    kept.append("NO_PROXY=localhost,127.0.0.1,::1")
    kept.append("no_proxy=localhost,127.0.0.1,::1")
    return kept
}

/// Proxy-variable names the re-stamp owns (uppercased for a
/// case-insensitive match): the six the live path stamps, plus
/// `ALL_PROXY`, which the live path never emits but a stale or foreign
/// frozen entry must not smuggle past dispatch as a second route.
private let restampedProxyNames: Set<String> = [
    "HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "NO_PROXY",
]

private func addingResourceEnvironment(
    _ values: [(String, String)],
    workspace: String,
    io: IsolatedIO,
    resources: RuntimeResourceManifest?,
    hostEnvironment: [String: String]?
) -> [(String, String)] {
    var values = values
    var present = Set(values.map(\.0))
    if let resources {
        values.removeAll { $0.0 == "HOME" || $0.0 == "TMPDIR" || $0.0 == "TEMP" || $0.0 == "TMP" }
        values.append(("HOME", resources.privateHome))
        values.append(("TMPDIR", resources.tmp))
        values.append(("TEMP", resources.tmp))
        values.append(("TMP", resources.tmp))
        if let pathIndex = values.firstIndex(where: { $0.0 == "PATH" }) {
            values[pathIndex].1 = "\(resources.bin):\(values[pathIndex].1)"
        }
        present = Set(values.map(\.0))
    } else if case .pseudoTerminal = io {
        values.removeAll { $0.0 == "TMPDIR" || $0.0 == "TEMP" || $0.0 == "TMP" }
        let tmpdir = "\(workspace)/\(ContainedCagePaths.tmpSubpath)"
        values.append(("TMPDIR", tmpdir))
        values.append(("TEMP", tmpdir))
        values.append(("TMP", tmpdir))
        present = Set(values.map(\.0))
    }
    // Claude Code keeps its own temp files in /tmp/claude-<uid> whatever
    // TMPDIR says, and the cage denies that; its variable moves them here.
    if let tmp = values.last(where: { $0.0 == "TMPDIR" })?.1 {
        values.removeAll { $0.0 == "CLAUDE_CODE_TMPDIR" }
        values.append(("CLAUDE_CODE_TMPDIR", tmp))
        present.insert("CLAUDE_CODE_TMPDIR")
    }
    let host = hostEnvironment ?? ProcessInfo.processInfo.environment
    for entry in resources?.profile.environment ?? [] {
        let value: String?
        switch entry.resolvedSource {
        case .hostVariable(let variable):
            value = host[variable]
        case .literal(let literal):
            value = literal
        case nil:
            continue
        }
        guard let value, !value.contains("\0"), value.utf8.count <= 8_192 else { continue }
        guard present.insert(entry.name).inserted else { continue }
        values.append((entry.name, value))
    }
    return values
}

private func addingKeychainEnvironment(
    _ values: [(String, String)],
    keychain: [(name: String, value: String)]
) -> [(String, String)] {
    var values = values
    // One entry per name: `execve` lookup returns the first match, so
    // duplicates would be dead entries that only confuse auditors. Profile
    // credentials replace an ambient host value of the same name — a host
    // copy winning would hand the cage the real key instead of the staged
    // one. Runtime-owned and proxy names are never replaced.
    let present = Set(values.map(\.0))
    var staged = Set<String>()
    for entry in keychain {
        // Cage-bound hardening: keychain entries are operator opt-in — the
        // only production caller reads them from the selected resource
        // profile (`WorkspaceSessionSupervisor.spawn`, via
        // `keychainEnvironment(forAgent:reader:)`), and an empty profile
        // section injects nothing — but they still cannot claim
        // runtime-managed names, invalid names, or insane values.
        // Secret-shaped names (`*_KEY`, `*_TOKEN`, ...) stay allowed: the
        // generic projection never sees this path, and delivering them is
        // the feature's purpose. A staged name replaces an ambient host
        // value of the same name so the cage receives the staged secret.
        guard ContainedEnvironmentPolicy.isValidName(entry.name),
            ContainedEnvironmentPolicy.isSaneValue(entry.value),
            entry.value.utf8.count <= 8_192,
            ContainedEnvironmentPolicy.isManagedByRuntime(entry.name) == false,
            entry.name.uppercased().hasSuffix("_PROXY") == false,
            staged.insert(entry.name).inserted
        else { continue }
        if present.contains(entry.name) {
            values.removeAll { $0.0 == entry.name }
        }
        values.append((entry.name, entry.value))
    }
    return values
}

func watchSeatbeltProcess(
    _ live: LiveSeatbeltChild,
    stop: RuntimeCancellation,
    onDeathObserved: (() -> Void)? = nil
) -> MountedSeatbeltOutcome {
    live.markWatchStarted()
    let outcome = waitForSeatbeltSession(
        root: live.pid,
        readEnd: live.handshakeRead,
        nonce: live.nonce,
        preface: live.handshakePreface,
        admission: live.admission,
        stop: stop,
        deadline: live.deadline,
        onTimedOut: { live.markTimedOut() },
        onEstablished: { live.markEstablished() },
        drain: { live.drainPending() },
        onDeathObserved: onDeathObserved,
        spared: { recorded in
            guard let helper = live.boxHolderHelper else { return [] }
            return BoxHolderSpare.holdersAndTheirs(
                among: recorded, root: live.pid, helper: helper, in: HostProcessTable.make())
        },
        endsItself: live.endsItself
    )
    if outcome.leftSomething { live.markLeftSomething() }
    if outcome.cancelled {
        // The clock starts at cancel, which is before this poll. The poll
        // stops at what that clock has left. It does not run its own two
        // seconds and then let detach arm a fresh 7.75s.
        CooperativeLaunchStop.noteCancel()
    }
    let sessionBudget = outcome.cancelled
        ? CooperativeLaunchStop.boundedWaitSinceCancel(
            cap: DiskImageCancelBudget.sessionDeathWait
        )
        : DiskImageCancelBudget.sessionDeathWait
    let dead = waitUntilSessionIsDead(
        pgid: live.pid,
        also: outcome.recordedPIDs.union([live.pid]),
        budget: sessionBudget
    )
    if dead {
        live.resources?.removeReportingFailure()
        // Released only once the VM is gone, and before any publish.
        if let workspace = live.placeholderWorkspace {
            MicroVMControlPlaceholders.shared.release(workspace: workspace)
        }
    }
    let mounted: MountedSeatbeltOutcome
    switch seatbeltWatchDisposition(cancelled: outcome.cancelled, leaderDead: dead) {
    case .cancelled:
        // The leader is dead. Publish only when the handshake completed.
        // Teardown still has to unmount; a mounted volume is not .cancelled.
        // A deadline stop is a cancel the watch requested itself; the
        // lifecycle record carries `endReason` "timeout" (`live.endReason`).
        mounted = MountedSeatbeltOutcome(
            result: .failure(.cancelled),
            publish: outcome.established && outcome.leftSomething == false
        )
    case .leaderStillAlive:
        // Cancel was requested and the leader is still alive. This is not
        // a finished cancel, and it is not a lifetime miss.
        mounted = MountedSeatbeltOutcome(
            result: .failure(.workspaceInodeBoundaryFailed),
            publish: false
        )
    case .lifetimeBoundaryFailed:
        mounted = MountedSeatbeltOutcome(result: .failure(.lifetimeBoundaryFailed), publish: false)
    case .proceed:
        if outcome.established, let status = outcome.status {
            mounted = MountedSeatbeltOutcome(
                result: .success(
                    IsolatedRunResult(established: EstablishedIsolation(live.session), exitStatus: status)
                ),
                publish: outcome.leftSomething == false
            )
        } else {
            mounted = MountedSeatbeltOutcome(
                result: .failure(.seatbeltNotEstablished),
                publish: false
            )
        }
    }
    if case .failure(let error) = mounted.result {
        live.recordTerminal(error)
    } else {
        live.recordTerminal(nil)
    }
    live.pty?.finish(status: outcome.status, timedOutAfter: live.timedOutAfter)
    let handshakeFD = live.takeHandshakeRead()
    if handshakeFD >= 0 {
        close(handshakeFD)
    }
    return mounted
}

private struct SeatbeltWaitOutcome {
    var established = false
    var cancelled = false
    var status: Int32?
    var recordedPIDs: Set<pid_t> = []
    var leftSomething = false
}

private func waitForSeatbeltSession(
    root: pid_t,
    readEnd: Int32,
    nonce: String,
    preface: Data = Data(),
    admission: RuntimeAdmissionSession,
    stop: RuntimeCancellation,
    deadline: ContinuousClock.Instant? = nil,
    onTimedOut: () -> Void = {},
    onEstablished: () -> Void,
    drain: () -> Void,
    onDeathObserved: (() -> Void)? = nil,
    spared: (Set<pid_t>) -> Set<pid_t> = { _ in [] },
    endsItself: Bool = false
) -> SeatbeltWaitOutcome {
    var outcome = SeatbeltWaitOutcome()
    let expected = Data(nonce.utf8)
    var matcher = HandshakePrefixMatcher(expected: expected, preface: preface)
    var recorded: Set<pid_t> = [root]
    var deadlineReached = false
    var reapedAtDeadline = false
    let waiter = SessionWatchWaiter()
    waiter.watch(recorded)
    waiter.watchRead(readEnd)
    var first = true
    while true {
        if first {
            first = false
        } else {
            // Sleeps until a known process forks, execs or exits, a pipe
            // has bytes, or the cap; a deadline due sooner shortens it.
            let untilDeadline = deadlineReached ? nil : deadline.map { deadline -> Double in
                let left = (deadline - ContinuousClock.now).components
                return Double(left.seconds) + Double(left.attoseconds) / 1e18 + 0.001
            }
            waiter.watchRead(admission.requestReadDescriptor)
            waiter.wait(upTo: untilDeadline ?? SessionWatchWaiter.cap)
        }
        // The deadline reuses the cancel path below: the same group kill,
        // reap and teardown budget. Marked before the request, so whoever
        // reads the cancel also sees why. A leader that already exited
        // ended on its own: its status stands and it is not a timeout.
        if let deadline, deadlineReached == false, stop.isRequested == false, ContinuousClock.now >= deadline {
            deadlineReached = true
            switch seatbeltDeadlineCheck(root: root) {
            case .exited(let status):
                outcome.status = status
                reapedAtDeadline = true
            case .running:
                onTimedOut()
                stop.request()
            }
        }
        if blockingWorkIsCancelled() || stop.isRequested {
            outcome.cancelled = true
            // Arm the shared clock before the leader reap. Detach later
            // adopts that clock instead of starting 7.75s from scratch.
            CooperativeLaunchStop.noteCancel()
            admission.finish()
        }
        if outcome.established == false {
            if matcher.append(readAvailable(readEnd, limit: expected.count)) {
                outcome.established = true
                onEstablished()
                waiter.forgetRead(readEnd)
            }
        }
        drain()
        if waiter.shouldWalk() {
            recorded.formUnion(visibleSessionPIDs(root: root))
            waiter.watch(recorded)
        }
        var status: Int32 = 0
        let waited = reapedAtDeadline ? -1 : waitpid(root, &status, WNOHANG)
        if waited == root {
            outcome.status = SecretRunExit.code(waitStatus: status)
        }
        let rootGone = waited == root || reapedAtDeadline
            || (waited < 0 && errno == ECHILD)
        if outcome.cancelled || rootGone {
            admission.finish()
            // Definitive leader death is session death: this branch kills
            // the group next, so authority ends here, before the reap and
            // group-drain tail — mirroring cancel(), where authority dies
            // before the reap completes. Fires at most once: this branch
            // returns. No fire on bare cancel: the leader may still be
            // alive, and cancel() already revoked synchronously.
            if rootGone {
                onDeathObserved?()
            }
            if endsItself, rootGone == false {
                AgentCageEnd.ask(root, limit: CooperativeLaunchStop.boundedWaitSinceCancel(cap: AgentCageEnd.limit))
            }
            recorded.formUnion(visibleSessionPIDs(root: root))
            // A box holder this run started keeps the VM the box's other
            // agents run in, and stops it itself after the last one.
            recorded.subtract(spared(recorded))
            terminateSession(pgid: root, also: recorded)
            if outcome.established == false {
                if matcher.append(readAvailable(readEnd, limit: expected.count)) {
                    outcome.established = true
                    onEstablished()
                }
            }
            if outcome.status == nil {
                let budget = outcome.cancelled
                    ? CooperativeLaunchStop.boundedWaitSinceCancel(
                        cap: DiskImageCancelBudget.leaderReap
                    )
                    : DiskImageCancelBudget.leaderReap
                outcome.status = reapLeaderStatus(root, budget: budget)
            }
            // The helper's last word is in the pipe once it is gone. A box
            // that never was ran nothing.
            outcome.leftSomething = endsItself && outcome.established
                && AgentCageEnd.saidOver(readAvailable(readEnd, limit: 2 * expected.count), nonce: nonce) == false
            outcome.recordedPIDs = recorded
            return outcome
        }
        if outcome.established {
            admission.service()
        }
    }
}

/// What the watch finds when a runtime's deadline arrives.
enum SeatbeltDeadlineCheck: Equatable {
    /// The leader had already exited, with this status; it was reaped here.
    case exited(Int32)
    /// The leader is still running: the deadline stops it.
    case running
}

/// Reaps the leader if it exited before the deadline check, so a runtime
/// that ended on its own at the deadline's edge keeps its status instead
/// of being reported as stopped by the deadline.
func seatbeltDeadlineCheck(root: pid_t) -> SeatbeltDeadlineCheck {
    var status: Int32 = 0
    guard waitpid(root, &status, WNOHANG) == root else { return .running }
    return .exited(SecretRunExit.code(waitStatus: status))
}

private func readAvailable(_ fd: Int32, limit: Int) -> Data {
    var bytes: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 256)
    while bytes.count < limit {
        let count = buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return read(fd, base, min(raw.count, limit - bytes.count))
        }
        if count > 0 {
            bytes.append(contentsOf: buffer.prefix(count))
            continue
        }
        if count < 0, errno == EINTR {
            continue
        }
        return Data(bytes)
    }
    return Data(bytes)
}

/// `POSIX_SPAWN_START_SUSPENDED` stops the child before its image runs.
func resumeSuspendedSeatbelt(_ pid: pid_t) -> Bool {
    guard pid > 1 else { return false }
    return kill(pid, SIGCONT) == 0
}

/// Continue a spawned child, then require a PTY leader to be its own
/// foreground group. Discard and inherit have no claim helper.
/// The reader starts only after the claim succeeds, so a failed proof does
/// not leave a thread on a master that is about to be closed.
func resumeAndClaimForeground(_ child: LiveSeatbeltChild) -> Result<Void, IsolationApplyError> {
    guard resumeSuspendedSeatbelt(child.pid) else {
        return .failure(.lifetimeBoundaryFailed)
    }
    guard let terminal = child.pty else {
        return .success(())
    }
    switch proveForegroundGroup(
        terminal,
        pid: child.pid,
        handshake: child.handshakeRead,
        nonce: Data(child.nonce.utf8)
    ) {
    case .claimed(let preface):
        child.handshakePreface = preface
        terminal.startReader()
        return .success(())
    case .cancelled:
        CooperativeLaunchStop.noteCancel()
        let budget = CooperativeLaunchStop.boundedWaitSinceCancel(
            cap: DiskImageCancelBudget.sessionDeathWait
        )
        let dead = child.end(budget: budget)
        if seatbeltWatchDisposition(cancelled: true, leaderDead: dead) == .cancelled {
            return .failure(.cancelled)
        }
        return .failure(.workspaceInodeBoundaryFailed)
    case .failed:
        _ = child.end()
        return .failure(.lifetimeBoundaryFailed)
    }
}

private func terminateSession(pgid: pid_t, also pids: Set<pid_t>) {
    if pgid > 1 {
        _ = kill(-pgid, SIGKILL)
    }
    for pid in pids where pid > 1 {
        _ = kill(pid, SIGKILL)
    }
}

/// After SIGKILL, poll `waitpid(WNOHANG)` for a short bound. A blocking
/// `waitpid` does not return when the leader is stuck in disk I/O.
/// `budget` is the leader-reap cap, already shortened by time spent since
/// cancel so this poll cannot run and then leave a full detach clock.
private func reapLeaderStatus(
    _ pid: pid_t,
    budget: TimeInterval = DiskImageCancelBudget.leaderReap
) -> Int32? {
    let deadline = Date().addingTimeInterval(max(0, budget))
    while true {
        var status: Int32 = 0
        let waited = waitpid(pid, &status, WNOHANG)
        if waited == pid {
            return SecretRunExit.code(waitStatus: status)
        }
        if waited < 0, errno == ECHILD {
            return nil
        }
        if Date() >= deadline { return nil }
        usleep(10_000)
    }
}

func waitUntilSessionIsDead(
    pgid: pid_t,
    also pids: Set<pid_t>,
    reap: Bool = true,
    budget: TimeInterval = DiskImageCancelBudget.sessionDeathWait
) -> Bool {
    let deadline = Date().addingTimeInterval(max(0, budget))
    // Always one reap+terminate pass, even at a zero budget: a leader
    // that already took SIGKILL is a zombie until `waitpid`, and the
    // kill-based checks below read a zombie as alive.
    while true {
        if reap {
            var status: Int32 = 0
            _ = waitpid(pgid, &status, WNOHANG)
        }
        terminateSession(pgid: pgid, also: pids)
        let gone = pids.allSatisfy { processIsGone($0) || (reap == false && sessionLeaderHasExited($0)) }
        if processGroupIsEmpty(pgid), gone {
            return true
        }
        if Date() >= deadline { break }
        usleep(10_000)
    }
    let gone = pids.allSatisfy { processIsGone($0) || (reap == false && sessionLeaderHasExited($0)) }
    return processGroupIsEmpty(pgid) && gone
}

/// SIGKILL the session leader's group.
/// `reap: false` does not `waitpid`, so the watch thread still collects the status.
func stopOwnedSession(leader: pid_t, reap: Bool = true) -> Bool {
    terminateSession(pgid: leader, also: [leader])
    if reap == false {
        return sessionLeaderHasExited(leader) || processIsGone(leader)
    }
    return waitUntilSessionIsDead(pgid: leader, also: visibleSessionPIDs(root: leader).union([leader]))
}

func processGroupIsEmpty(_ pgid: pid_t) -> Bool {
    guard pgid > 1 else { return false }
    return kill(-pgid, 0) == -1 && errno == ESRCH
}

func processIsGone(_ pid: pid_t) -> Bool {
    guard pid > 1 else { return true }
    if kill(pid, 0) == 0 {
        return false
    }
    return errno == ESRCH
}

private enum ForegroundProof {
    case claimed(Data)
    case cancelled
    case failed
}

/// Polls until the session leader is the foreground group, the leader has
/// exited after the post-claim handshake, or the deadline passes.
/// Two seconds is the claim itself, not a test timeout. A live mismatch
/// is `.failed`.
private func proveForegroundGroup(
    _ terminal: RuntimeTerminal,
    pid: pid_t,
    handshake: Int32,
    nonce: Data
) -> ForegroundProof {
    let deadline = Date().addingTimeInterval(2)
    while true {
        if blockingWorkIsCancelled() {
            return .cancelled
        }
        let exited = sessionLeaderHasExited(pid) || processIsGone(pid)
        if exited == false, foregroundGroupIsLeader(terminal, pid: pid) {
            return .claimed(Data())
        }
        if exited {
            let queued = readAvailable(handshake, limit: max(nonce.count, 1))
            if deadLeaderClaimedByHandshake(queued: queued, nonce: nonce) {
                return .claimed(queued)
            }
            return .failed
        }
        if Date() >= deadline {
            return .failed
        }
        usleep(1_000)
    }
}

/// True when `pid` is the foreground group of `slavePath`.
///
/// `TIOCGPGRP` on the master is the first read. The parent is not in the
/// child's session, so that ioctl can return `ENOTTY` even after the claim.
/// `proc_bsdinfo.e_tpgid` is the same foreground group, and `e_tdev` must be
/// this slave. A live child that is not that group still fails the launch.
private func foregroundGroupIsLeader(_ terminal: RuntimeTerminal, pid: pid_t) -> Bool {
    if let group = terminal.foregroundProcessGroup() {
        return group == pid
    }
    #if os(macOS)
    return sessionLeaderIsForeground(pid, slavePath: terminal.slavePath)
    #else
    return false
    #endif
}

#if os(macOS)
private func sessionLeaderIsForeground(_ pid: pid_t, slavePath: String) -> Bool {
    guard pid > 1 else { return false }
    var info = proc_bsdinfo()
    errno = 0
    let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
    let wrote = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
    guard wrote > 0 else { return false }
    guard info.pbi_pgid == UInt32(pid), Int(info.e_tpgid) == Int(pid) else { return false }
    guard info.e_tdev != 0 else { return false }
    var status = stat()
    guard slavePath.withCString({ stat($0, &status) == 0 }) else { return false }
    return info.e_tdev == UInt32(truncatingIfNeeded: status.st_rdev)
}
#endif

#endif
