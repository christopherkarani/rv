#if os(macOS)
import Darwin
import Foundation
import RVDomain
import RVIPC
import RVPolicy
import Synchronization

private struct Reply {
    var message: WorkspaceControlResponseFrame
    var endConnection = false
    var retire = false
    /// Runs after the reply frame is written, so streamed bytes cannot precede it.
    var afterSend: (() -> Void)?
}

private final class CloseGate: Sendable {
    private let group = DispatchGroup()
    private let state = Mutex(false)

    init() {
        group.enter()
    }

    /// Idempotent: only the first signal balances the initial `enter`.
    func signal() {
        let first = state.withLock { signaled -> Bool in
            if signaled { return false }
            signaled = true
            return true
        }
        if first {
            group.leave()
        }
    }

    func wait() {
        group.wait()
    }

    /// Bounded wait. Returns true when `signal` fired before the timeout.
    func wait(timeout: DispatchTime) -> Bool {
        group.wait(timeout: timeout) == .success
    }
}

private final class WorkspaceControlConnection: Sendable {
    let id = UUID()
    let peer: PlatformPeerEvidence
    private let flags: Mutex<ConnectionFlags>
    /// Serializes frames. `flags` is not held across the write, so a slow
    /// client cannot stall accept, but two writers cannot interleave bytes.
    private let sendLock = Mutex<Void>(())

    private struct ConnectionFlags {
        var fd: Int32
        var hello = false
        var closed = false
    }

    init(fd: Int32, peer: PlatformPeerEvidence) {
        self.peer = peer
        self.flags = Mutex(ConnectionFlags(fd: fd))
    }

    var isHello: Bool {
        flags.withLock { $0.hello }
    }

    func markHello() {
        flags.withLock { $0.hello = true }
    }

    func send(_ message: WorkspaceControlResponseFrame) -> Bool {
        guard let body = WorkspaceControlCodec.encodeResponse(message) else { return false }
        let fd = flags.withLock { flags -> Int32 in
            guard flags.closed == false, flags.fd >= 0 else { return -1 }
            return Darwin.dup(flags.fd)
        }
        guard fd >= 0 else { return false }
        let ok = sendLock.withLock { _ in
            WorkspaceControlSocket.writeFrame(fd: fd, body: body)
        }
        Darwin.close(fd)
        return ok
    }

    func socketFD() -> Int32 {
        flags.withLock { flags in
            flags.closed ? -1 : flags.fd
        }
    }

    /// Unblock a read without releasing the descriptor. The serve thread closes it.
    func interrupt() {
        flags.withLock { flags in
            guard flags.closed == false, flags.fd >= 0 else { return }
            _ = Darwin.shutdown(flags.fd, SHUT_RDWR)
        }
    }

    /// Shutdown and close exactly once. A later caller observes `closed` and
    /// does not touch the descriptor after it can be reused.
    func closeSocket() {
        let fd = flags.withLock { flags -> Int32 in
            if flags.closed { return -1 }
            flags.closed = true
            let fd = flags.fd
            flags.fd = -1
            return fd
        }
        guard fd >= 0 else { return }
        _ = Darwin.shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }
}

/// Control plane for one live workspace. It does not render a UI.
final class WorkspaceHostServer: Sendable {
    let endpoint: WorkspaceEndpoint
    let principalAuthority: WorkspacePrincipalAuthority
    private let supervisor: WorkspaceSessionSupervisor
    private let hostID: WorkspaceHostID
    private let credential: WorkspaceOwnerCredential
    private let sessionStore: RuntimeSessionStore
    private let resourcePolicy: RuntimeResourcePolicy
    private let reloadResourcePolicy: (@Sendable () -> RuntimeResourcePolicy?)?
    private let agentDefinitions: AgentDefinitionSet
    private let advertisedFeatures: [String]
    private let admission: RuntimeAdmissionConfiguration
    private let listenFD: Int32
    private let endpointFile: URL
    private let socketDirectory: String
    private let removeSocketDirectory: Bool
    private let registry = Mutex<Registry>(Registry())
    private let gate = CloseGate()
    /// Serializes the TUI's ensure-terminal operation across independent
    /// Workspace Host clients.
    private let terminalEnsureLock = NSLock()
    /// Launch-family ensures that have reached `terminalEnsureLock` after
    /// the pre-parse phase gate. Tests wait on this so a close can land
    /// in the queued window; it is not a lock.
    private let ensureLockArrivals = Mutex(0)

    private struct Registry {
        var connections: [UUID: WorkspaceControlConnection] = [:]
        var retired = false
    }

    private init(
        supervisor: WorkspaceSessionSupervisor,
        hostID: WorkspaceHostID,
        credential: WorkspaceOwnerCredential,
        endpoint: WorkspaceEndpoint,
        sessionStore: RuntimeSessionStore,
        resourcePolicy: RuntimeResourcePolicy,
        reloadResourcePolicy: (@Sendable () -> RuntimeResourcePolicy?)? = nil,
        agentDefinitions: AgentDefinitionSet,
        advertisedFeatures: [String],
        admission: RuntimeAdmissionConfiguration,
        listenFD: Int32,
        endpointFile: URL,
        socketDirectory: String,
        removeSocketDirectory: Bool
    ) {
        self.supervisor = supervisor
        self.hostID = hostID
        self.principalAuthority = WorkspacePrincipalAuthority(
            registry: supervisor.agentInstances,
            workspace: supervisor.id,
            host: hostID
        )
        self.credential = credential
        self.endpoint = endpoint
        self.sessionStore = sessionStore
        self.resourcePolicy = resourcePolicy
        self.reloadResourcePolicy = reloadResourcePolicy
        self.agentDefinitions = agentDefinitions
        self.advertisedFeatures = advertisedFeatures
        self.admission = admission
        self.listenFD = listenFD
        self.endpointFile = endpointFile
        self.socketDirectory = socketDirectory
        self.removeSocketDirectory = removeSocketDirectory
    }

    private func parseLaunch(_ fields: WorkspaceControlRequestPayload.Launch) -> Result<LaunchRuntimePayload, WorkspaceControlCode> {
        LaunchRuntimePayload.parse(fields, resourcePolicy: resourcePolicy, reloading: reloadResourcePolicy, project: supervisor.snapshot.originalPath.rawValue)
    }
    static func start(
        supervisor: WorkspaceSessionSupervisor,
        configurationDirectory: URL,
        sessionStore: RuntimeSessionStore,
        resourcePolicy: RuntimeResourcePolicy = .empty,
        reloadResourcePolicy: (@Sendable () -> RuntimeResourcePolicy?)? = nil,
        agentDefinitions: AgentDefinitionSet = .empty,
        advertisedFeatures: [String]? = nil,
        admission: RuntimeAdmissionConfiguration
    ) -> Result<WorkspaceHostServer, WorkspaceHostFailure> {
        guard let credential = supervisor.ownerCredential() else {
            return .failure(.endpointUnavailable)
        }
        let canonical = supervisor.snapshot.originalPath.rawValue
        let endpointFile = WorkspaceHostLocation.endpointFile(
            in: configurationDirectory,
            canonicalPath: canonical
        )
        WorkspaceEndpointStore.retireStale(at: endpointFile)
        let prepared: (path: String, directory: String, removeDirectory: Bool)
        switch WorkspaceEndpointStore.prepareSocket(
            configurationDirectory: configurationDirectory,
            canonicalPath: canonical
        ) {
        case .failure:
            return .failure(.endpointUnavailable)
        case .success(let value):
            prepared = value
        }
        let listened: (Int32, WorkspaceSocketIdentity)
        switch WorkspaceControlSocket.openListener(path: prepared.path) {
        case .failure:
            if prepared.removeDirectory {
                _ = prepared.directory.withCString { rmdir($0) }
            }
            return .failure(.endpointUnavailable)
        case .success(let value):
            listened = value
        }
        let hostID = WorkspaceHostID()
        let record = WorkspaceEndpointRecord(
            v: WorkspaceControlLimits.version,
            host: hostID.rawValue,
            workspace: supervisor.id.rawValue,
            canonicalPath: canonical,
            socketPath: prepared.path,
            socketDevice: listened.1.device,
            socketInode: listened.1.inode,
            ownerToken: credential.token,
            lockPath: credential.lockPath,
            lockDevice: credential.lockDevice,
            lockInode: credential.lockInode,
            uid: UInt32(getuid()),
            pid: getpid()
        )
        let wrote = WorkspaceEndpointStore.write(record, to: endpointFile)
        let recorded = wrote && supervisor.recordHostStarted(hostID.rawValue)
        guard recorded else {
            Darwin.close(listened.0)
            _ = WorkspaceControlSocket.unlinkOwnedSocket(prepared.path)
            if prepared.removeDirectory {
                _ = prepared.directory.withCString { rmdir($0) }
            }
            _ = endpointFile.path.withCString { unlink($0) }
            return .failure(.endpointUnavailable)
        }
        // Before the first launch can arrive: every runtime starts capped.
        supervisor.configureProcessLimits(resourcePolicy.limits)
        let server = WorkspaceHostServer(
            supervisor: supervisor,
            hostID: hostID,
            credential: credential,
            endpoint: record.endpoint(),
            sessionStore: sessionStore,
            resourcePolicy: resourcePolicy,
            reloadResourcePolicy: reloadResourcePolicy,
            agentDefinitions: agentDefinitions,
            advertisedFeatures: advertisedFeatures ?? [
                WorkspaceControlFeature.identityAgentLaunchV1,
                WorkspaceControlFeature.ensureTerminalRuntime,
                WorkspaceControlFeature.resizeLeaseAuthority,
                WorkspaceControlFeature.runtimeResourceProfilesV1,
                WorkspaceControlFeature.terminalReplayBatchesV1,
                WorkspaceControlFeature.microVMLaunchV1,
                WorkspaceControlFeature.runtimeTimeoutV1,
            ],
            admission: admission,
            listenFD: listened.0,
            endpointFile: endpointFile,
            socketDirectory: prepared.directory,
            removeSocketDirectory: prepared.removeDirectory
        )
        server.startAccepting()
        return .success(server)
    }

    func waitForClose() {
        gate.wait()
    }

    /// Bounded close wait for callers that must not block forever. The
    /// daemon lifetime wait in `WorkspaceHostProcess.run` keeps the
    /// unbounded variant deliberately; this one exists for tests and
    /// shutdown paths with a kill budget. Returns false on timeout.
    func waitForClose(timeout: DispatchTime) -> Bool {
        gate.wait(timeout: timeout)
    }

    /// Drops the control endpoint. Does not close the workspace.
    func stop() {
        principalAuthority.close()
        retire(excluding: nil, notify: false)
    }

    private func startAccepting() {
        let server = self
        let thread = Thread {
            server.acceptLoop()
        }
        thread.name = "rv-workspace-accept"
        thread.start()
    }

    private func acceptLoop() {
        while registry.withLock({ $0.retired }) == false {
            let client = accept(listenFD, nil, nil)
            if client < 0 {
                let error = errno
                switch WorkspaceAcceptLoop.action(
                    for: error,
                    retired: registry.withLock { $0.retired }
                ) {
                case .stop:
                    return
                case .retryImmediately:
                    continue
                case .retryAfterPause:
                    usleep(50_000)
                    continue
                }
            }
            if registry.withLock({ $0.retired }) {
                Darwin.close(client)
                return
            }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            var one: Int32 = 1
            _ = setsockopt(
                client,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &one,
                socklen_t(MemoryLayout<Int32>.size)
            )
            adopt(client)
        }
    }

    private func adopt(_ fd: Int32) {
        let trust = (try? ProtectedPeerTrustConfiguration.installed()) ?? .denyAll
        guard let peer = try? WorkspacePeerAuthenticator.capture(fd: fd, trust: trust),
            peer.effectiveUserID == getuid(), peer.componentRole != nil
        else {
            let refusal = WorkspaceControlResponseFrame.failure(
                id: nil,
                operation: .hello,
                code: .unauthorizedClient
            )
            if let body = WorkspaceControlCodec.encodeResponse(refusal) {
                _ = WorkspaceControlSocket.writeFrame(fd: fd, body: body)
            }
            Darwin.close(fd)
            return
        }
        let connection = WorkspaceControlConnection(fd: fd, peer: peer)
        let stored = registry.withLock { state -> Bool in
            guard state.retired == false,
                state.connections.count < WorkspaceControlLimits.maxConnections
            else {
                return false
            }
            state.connections[connection.id] = connection
            return true
        }
        guard stored else {
            connection.closeSocket()
            return
        }
        let server = self
        let thread = Thread {
            server.serve(connection)
        }
        thread.name = "rv-workspace-client"
        thread.start()
    }

    private func serve(_ connection: WorkspaceControlConnection) {
        defer {
            supervisor.detachTerminalClient(connection.id)
            registry.withLock { $0.connections[connection.id] = nil }
            connection.closeSocket()
        }
        while registry.withLock({ $0.retired }) == false {
            let fd = connection.socketFD()
            if fd < 0 { return }
            switch WorkspaceControlSocket.readFrame(fd: fd, timeout: nil) {
            case .failure:
                return
            case .success(let body):
                let reply = respond(body, connection: connection)
                let sent = connection.send(reply.message)
                if sent {
                    reply.afterSend?()
                } else if reply.afterSend != nil {
                    supervisor.detachTerminalClient(connection.id)
                }
                if reply.retire {
                    retire(excluding: connection.id, notify: true)
                }
                if reply.endConnection || reply.retire {
                    return
                }
            }
        }
    }

    private func respond(_ body: Data, connection: WorkspaceControlConnection) -> Reply {
        switch WorkspaceControlCodec.decodeRequest(body) {
        case .incompatible:
            return Reply(
                message: WorkspaceControlResponseFrame.failure(
                    id: nil,
                    operation: .hello,
                    code: .incompatibleProtocol
                ),
                endConnection: true
            )
        case .invalid:
            return Reply(
                message: WorkspaceControlResponseFrame.failure(
                    id: nil,
                    operation: .ping,
                    code: .invalidRequest
                )
            )
        case .frame(let message):
            guard message.id != nil else {
                return Reply(
                    message: WorkspaceControlResponseFrame.failure(
                        request: message,
                        code: .invalidRequest
                    )
                )
            }
            if connection.isHello == false {
                return hello(message, connection: connection)
            }
            return operation(message, connection: connection)
        }
    }

    private func hello(
        _ message: WorkspaceControlRequestFrame,
        connection: WorkspaceControlConnection
    ) -> Reply {
        guard case .hello(let hello) = message.payload,
            hello.token == credential.token
        else {
            return Reply(
                message: WorkspaceControlResponseFrame.failure(
                    id: message.id,
                    operation: .hello,
                    code: .unauthorizedClient
                ),
                endConnection: true
            )
        }
        connection.markHello()
        return Reply(
            message: WorkspaceControlResponseFrame(
                id: message.id,
                ok: true,
                payload: .hello(.init(
                    workspace: supervisor.id.rawValue,
                    host: hostID.rawValue
                ))
            )
        )
    }

    private func operation(
        _ message: WorkspaceControlRequestFrame,
        connection: WorkspaceControlConnection
    ) -> Reply {
        guard let op = message.operation else {
            return Reply(message: failure(message, .invalidRequest))
        }
        guard WorkspaceOperationAuthorization.permits(op, peer: connection.peer) else {
            return Reply(message: failure(message, .unauthorizedClient))
        }
        // Ops that name a runtime: one launched through the permit
        // ceremony stays closed to every peer (its permit covered the
        // initial IO mode only). Unknown runtimes fall through to the
        // handlers, which answer `runtimeNotFound`.
        if let runtime = message.payload.targetRuntime {
            let bound = supervisor.agentInstances.instance(
                forRuntime: RuntimeSessionID(rawValue: runtime))?.cameThroughPermit ?? false
            guard WorkspaceOperationAuthorization.permits(
                op, peer: connection.peer, runtimeHasAgentInstance: bound)
            else {
                return Reply(message: failure(message, .requiresOperatorPermit))
            }
        }
        // Coming home ends every runtime in the workspace and publishes
        // the volume. While a permit-launched runtime still runs, that is
        // the same fence: the CLI may not end a session the owner reviewed.
        if op == .closeWorkspace {
            let bound = supervisor.runtimeFacts().contains { fact in
                fact.running
                    && supervisor.agentInstances.instance(
                        forRuntime: RuntimeSessionID(rawValue: fact.id))?.cameThroughPermit ?? false
            }
            guard WorkspaceOperationAuthorization.permits(
                op, peer: connection.peer, runtimeHasAgentInstance: bound)
            else {
                return Reply(message: failure(message, .requiresOperatorPermit))
            }
        }
        switch message.payload {
        case .hello, .unsupported, .unknown:
            return Reply(message: failure(message, .invalidRequest))
        case .capabilities:
            return Reply(
                message: WorkspaceControlResponseFrame(
                    id: message.id,
                    ok: true,
                    payload: .capabilities(.init(features: advertisedFeatures))
                )
            )
        case .ping:
            return Reply(
                message: WorkspaceControlResponseFrame(
                    id: message.id,
                    ok: true,
                    payload: .ping(.init(host: hostID.rawValue))
                )
            )
        case .describeWorkspace:
            return Reply(message: describe(message))
        case .listRuntimes:
            return Reply(message: list(message))
        case .launchRuntime, .launchAgentRuntime, .launchCustomRuntime,
            .ensureTerminalRuntime, .cancelRuntime:
            return launchFamily(message)
        case .closeWorkspace:
            return close(message, connection: connection)
        case .detach:
            return Reply(
                message: WorkspaceControlResponseFrame(
                    id: message.id,
                    ok: true,
                    payload: .detach
                ),
                endConnection: true
            )
        case .subscribeTerminal(let fields):
            return subscribe(fields, request: message, connection: connection)
        case .unsubscribeTerminal(let fields):
            return unsubscribe(fields, request: message, connection: connection)
        case .terminalInput(let fields):
            return input(fields, request: message, connection: connection)
        case .acquireTerminalInput(let fields):
            return acquire(fields, request: message, connection: connection)
        case .releaseTerminalInput(let fields):
            return release(fields, request: message, connection: connection)
        case .resizeTerminal(let fields):
            return resize(fields, request: message, connection: connection)
        }
    }

    private func describe(_ message: WorkspaceControlRequestFrame) -> WorkspaceControlResponseFrame {
        let snapshot = supervisor.snapshot
        guard snapshot.originalPath.rawValue.utf8.count <= WorkspaceControlLimits.maxProjectBytes else {
            return failure(message, .invalidRequest)
        }
        let attached = registry.withLock { state in
            state.connections.values.filter(\.isHello).count
        }
        return WorkspaceControlResponseFrame(
            id: message.id,
            ok: true,
            payload: .describeWorkspace(.init(
                workspace: snapshot.id.rawValue,
                host: hostID.rawValue,
                phase: snapshot.phase.rawValue,
                project: snapshot.originalPath.rawValue,
                attached: attached
            ))
        )
    }

    private func list(_ message: WorkspaceControlRequestFrame) -> WorkspaceControlResponseFrame {
        supervisor.pruneFinishedRuntimes(limit: WorkspaceControlLimits.maxRuntimes)
        let facts = supervisor.runtimeFacts()
        guard facts.count <= WorkspaceControlLimits.maxRuntimes else {
            return failure(message, .runtimeLimit)
        }
        return WorkspaceControlResponseFrame(
            id: message.id,
            ok: true,
            payload: .listRuntimes(.init(runtimes: facts.map {
                WorkspaceRuntimeReport(
                    runtime: $0.id,
                    hook: $0.hookHost,
                    running: $0.running,
                    terminal: $0.terminal,
                    rows: $0.rows,
                    columns: $0.columns,
                    inputOwner: $0.inputOwner
                )
            }))
        )
    }

    /// Launch-family dispatch. The parse layer validates the op's
    /// payload; the switch routes fully-validated payloads to the
    /// per-op cores. Other ops never reach here.
    private func launchFamily(_ message: WorkspaceControlRequestFrame) -> Reply {
        // Phase gate sits exactly where the legacy handlers gated: launch
        // and ensure refuse a non-accepting workspace before validating;
        // cancel and the identity door never gated on phase. Ensure
        // rechecks under `terminalEnsureLock` — close does not take that
        // lock, so a queued request must not reuse a still-running terminal.
        if message.operation == .launchRuntime || message.operation == .ensureTerminalRuntime {
            let phase = supervisor.snapshot.phase
            guard phase.acceptsRuntime else {
                return Reply(message: failure(
                    message,
                    workspaceControlCode(.notAcceptingRuntime(phase))
                ))
            }
        }
        switch message.payload {
        case .launchRuntime(let fields):
            switch parseLaunch(fields) {
            case .failure(let code):
                return Reply(message: failure(message, code))
            case .success(let payload):
                return Reply(message: launchCore(
                    payload,
                    request: message,
                    responseOp: .launchRuntime
                ))
            }
        case .launchAgentRuntime, .launchCustomRuntime:
            // The payload documents the op's contract, but the deny door
            // consumes no fields: any request, valid or not, is denied
            // identically.
            return Reply(message: failure(message, .requiresOperatorPermit))
        case .ensureTerminalRuntime(let fields):
            switch EnsureTerminalRuntimePayload.parse(fields) {
            case .failure(let code):
                return Reply(message: failure(message, code))
            case .success(let payload):
                return Reply(message: ensureCore(payload, request: message))
            }
        case .cancelRuntime(let fields):
            switch CancelRuntimePayload.parse(fields) {
            case .failure(let code):
                return Reply(message: failure(message, code))
            case .success(let payload):
                return Reply(message: cancelCore(payload, request: message))
            }
        default:
            // Unreachable: the caller matched a launch-family op.
            return Reply(message: failure(message, .invalidRequest))
        }
    }

    /// Internal for direct-handler tests: exercises the
    /// wire-to-supervisor wiring without socket peer authentication.
    func ensureTerminalRuntime(_ message: WorkspaceControlRequestFrame) -> WorkspaceControlResponseFrame {
        terminalEnsureLock.lock()
        defer { terminalEnsureLock.unlock() }

        let phase = supervisor.snapshot.phase
        guard phase.acceptsRuntime else {
            return failure(message, workspaceControlCode(.notAcceptingRuntime(phase)))
        }
        guard case .ensureTerminalRuntime(let fields) = message.payload else {
            return failure(message, .invalidRequest)
        }
        switch EnsureTerminalRuntimePayload.parse(fields) {
        case .failure(let code):
            return failure(message, code)
        case .success(let payload):
            return ensureLocked(payload, request: message)
        }
    }

    private func ensureCore(
        _ payload: EnsureTerminalRuntimePayload,
        request: WorkspaceControlRequestFrame
    ) -> WorkspaceControlResponseFrame {
        ensureLockArrivals.withLock { $0 += 1 }
        terminalEnsureLock.lock()
        defer { terminalEnsureLock.unlock() }
        return ensureLocked(payload, request: request)
    }

    private func ensureLocked(
        _ payload: EnsureTerminalRuntimePayload,
        request: WorkspaceControlRequestFrame
    ) -> WorkspaceControlResponseFrame {
        // Close flips the phase before it stops children, and it does not
        // take this lock. A request that already passed the pre-parse gate
        // can be blocked here and resume in `.closing` while the terminal
        // is still running. Refuse before the reuse shortcut.
        let phase = supervisor.snapshot.phase
        guard phase.acceptsRuntime else {
            return failure(request, workspaceControlCode(.notAcceptingRuntime(phase)))
        }
        // An explicit profile rides along to creation, where launch()
        // adjudicates it; the existing-runtime shortcut below stays
        // ID-agnostic, matching the client's re-attach to the first
        // terminal runtime. The shortcut is executable-agnostic too, by
        // design: `ensure` names the workspace's canonical shell terminal
        // and concurrent callers converge on one runtime. Callers that
        // need a specific command use `launchRuntime`. A reused runtime
        // keeps the grants it was created with, which may be fewer than
        // requested, never more.
        //
        // The payload gated entry; creation re-enters launch() with the
        // original request so the profile lookup and phase re-gate stay
        // exactly on the legacy path.
        supervisor.pruneFinishedRuntimes(limit: WorkspaceControlLimits.maxRuntimes)
        if let existing = supervisor.runtimeFacts()
            .filter({ $0.running && $0.terminal })
            .sorted(by: { $0.id.uuidString < $1.id.uuidString })
            .first
        {
            return WorkspaceControlResponseFrame(
                id: request.id,
                ok: true,
                payload: .ensureTerminalRuntime(.init(
                    runtime: existing.id,
                    hook: existing.hookHost,
                    running: true,
                    rows: existing.rows,
                    columns: existing.columns,
                    terminal: true,
                    inputOwner: existing.inputOwner,
                    created: false
                ))
            )
        }
        return launch(request, responseOp: .ensureTerminalRuntime)
    }

    /// Internal for the Step 8 direct-handler test: exercises the
    /// wire-to-supervisor wiring without socket peer authentication.
    func launch(
        _ message: WorkspaceControlRequestFrame,
        responseOp: WorkspaceControlOp = .launchRuntime
    ) -> WorkspaceControlResponseFrame {
        let phase = supervisor.snapshot.phase
        guard phase.acceptsRuntime else {
            return failure(message, workspaceControlCode(.notAcceptingRuntime(phase)))
        }
        // Creation from `ensureLocked` re-enters here with the ensure
        // frame; both ops carry the same launch fields.
        let fields: WorkspaceControlRequestPayload.Launch
        switch message.payload {
        case .launchRuntime(let launch), .ensureTerminalRuntime(let launch):
            fields = launch
        default:
            return failure(message, .invalidRequest)
        }
        switch parseLaunch(fields) {
        case .failure(let code):
            return failure(message, code)
        case .success(let payload):
            return launchCore(payload, request: message, responseOp: responseOp)
        }
    }

    private func launchCore(
        _ payload: LaunchRuntimePayload,
        request: WorkspaceControlRequestFrame,
        responseOp: WorkspaceControlOp
    ) -> WorkspaceControlResponseFrame {
        let plan = compileContainedPlan(workspace: supervisor.snapshot.policyWorkspace)
        let result = supervisor.launchLegacy(
            host: payload.hook,
            command: payload.command,
            plan: plan,
            io: payload.io,
            resourceProfile: payload.resourceProfile,
            microVM: payload.microVM,
            admission: admission,
            sessionStore: sessionStore,
            runningLimit: WorkspaceControlLimits.maxRuntimes,
            timeoutSeconds: payload.timeoutSeconds
        )
        return launchResponse(request, responseOp: responseOp, io: payload.io, result: result)
    }

    private func launchResponse(
        _ message: WorkspaceControlRequestFrame, responseOp: WorkspaceControlOp, io: IsolatedIO,
        result: Result<RunningRuntime, WorkspaceSessionError>
    ) -> WorkspaceControlResponseFrame {
        switch result {
        case .failure(.apply(.resourceStagingFailed(let detail))):
            return failure(message, .resourceStagingFailed, detail: detail)
        case .failure(let error):
            return failure(message, workspaceControlCode(error), detail: workspaceControlDetail(error))
        case .success(let running):
            let fact = supervisor.runtimeFacts().first { $0.id == running.id.rawValue }
            supervisor.pruneFinishedRuntimes(limit: WorkspaceControlLimits.maxRuntimes)
            let launchedTerminal: Bool
            let launchedRows: Int?
            let launchedColumns: Int?
            if case .pseudoTerminal(let rows, let columns) = io {
                launchedTerminal = true
                launchedRows = rows
                launchedColumns = columns
            } else {
                launchedTerminal = false
                launchedRows = nil
                launchedColumns = nil
            }
            let launched = WorkspaceControlResponsePayload.Launch(
                runtime: running.id.rawValue,
                hook: running.session.host?.rawValue,
                running: fact?.running ?? true,
                rows: fact?.rows ?? launchedRows,
                columns: fact?.columns ?? launchedColumns,
                terminal: (fact?.terminal ?? false) || launchedTerminal,
                inputOwner: fact?.inputOwner ?? false,
                created: responseOp == .ensureTerminalRuntime ? true : nil
            )
            return WorkspaceControlResponseFrame(
                id: message.id,
                ok: true,
                payload: responseOp == .ensureTerminalRuntime
                    ? .ensureTerminalRuntime(launched)
                    : .launchRuntime(launched)
            )
        }
    }

    /// Builds the prepare-only RPC handler for the service bridge. The closure
    /// resolves, prepares, and describes; it cannot dispatch or launch.
    func makePrepareHandler() -> HostPrepareHandler {
        { [supervisor, agentDefinitions, hostID, generation = principalAuthority.generation] request in
            WorkspaceHostPrepareHandler.prepare(
                request,
                supervisor: supervisor,
                definitions: agentDefinitions,
                host: hostID,
                generation: generation,
                project: supervisor.snapshot.originalPath.rawValue)
        }
    }

    /// Builds the redemption RPC handler for the service bridge. The closure
    /// verifies an authenticated permit-consumption commit against this
    /// host's retained prepared operation and dispatches it at most once.
    /// rvd sends a commit only after atomically consuming the server-held
    /// permit; the supervisor's acceptance fence makes any duplicate commit
    /// safe.
    func makeRedeemHandler() -> HostRedeemHandler {
        { [supervisor, sessionStore, admission, hostID, generation = principalAuthority.generation] request in
            WorkspaceHostRedeemHandler.redeem(
                request,
                supervisor: supervisor,
                sessionStore: sessionStore,
                admission: admission,
                host: hostID,
                generation: generation)
        }
    }

    /// Identity-launch operations are reserved protocol cases that never
    /// launch directly: every launch flows through the prepare→permit→redeem
    /// ceremony. This door answers with the machine-readable
    /// `requiresOperatorPermit` code instead of spawning. The
    /// authorization fence above denies these ops first, so this denial
    /// is defense in depth. Internal so tests pin the invariant.
    func launchIdentity(_ message: WorkspaceControlRequestFrame) -> WorkspaceControlResponseFrame {
        failure(message, .requiresOperatorPermit)
    }

    private func subscribe(
        _ fields: WorkspaceControlRequestPayload.Subscribe,
        request message: WorkspaceControlRequestFrame,
        connection: WorkspaceControlConnection
    ) -> Reply {
        guard let runtime = fields.runtime else {
            return Reply(message: failure(message, .invalidRequest))
        }
        let client = connection.id
        let windowNotices = fields.features?.contains(WorkspaceControlFeature.terminalWindowNoticesV1) == true
        let replayBatches = fields.features?.contains(WorkspaceControlFeature.terminalReplayBatchesV1) == true
        let exitReasons = fields.features?.contains(WorkspaceControlFeature.runtimeExitReasonV1) == true
        switch supervisor.subscribeTerminal(
            runtime: runtime, client: client,
            emit: { notice in
                connection.send(workspaceTerminalMessage(notice, runtime: runtime, exitReasons: exitReasons))
            },
            windowNotices: windowNotices,
            replayBatches: replayBatches
        ) {
        case .failure(let code):
            return Reply(message: failure(message, code))
        case .success:
            let window = supervisor.terminalWindow(runtime: runtime)
            return Reply(
                message: WorkspaceControlResponseFrame(
                    id: message.id,
                    ok: true,
                    payload: .subscribeTerminal(.init(
                        runtime: runtime,
                        rows: window?.rows,
                        columns: window?.columns,
                        terminal: true
                    ))
                ),
                afterSend: { [supervisor] in
                    supervisor.activateTerminal(runtime: runtime, client: client)
                }
            )
        }
    }

    private func unsubscribe(
        _ fields: WorkspaceControlRequestPayload.RuntimeRef,
        request message: WorkspaceControlRequestFrame,
        connection: WorkspaceControlConnection
    ) -> Reply {
        guard let runtime = fields.runtime else {
            return Reply(message: failure(message, .invalidRequest))
        }
        switch supervisor.unsubscribeTerminal(runtime: runtime, client: connection.id) {
        case .failure(let code):
            return Reply(message: failure(message, code))
        case .success:
            return Reply(
                message: WorkspaceControlResponseFrame(
                    id: message.id,
                    ok: true,
                    payload: .unsubscribeTerminal(.init(runtime: runtime))
                )
            )
        }
    }

    private func input(
        _ fields: WorkspaceControlRequestPayload.TerminalInput,
        request message: WorkspaceControlRequestFrame,
        connection: WorkspaceControlConnection
    ) -> Reply {
        guard let runtime = fields.runtime, let encoded = fields.bytes,
            let data = TerminalBytesCodec.decode(encoded, maximum: TerminalStreamLimits.maximumInputBytes),
            data.isEmpty == false
        else {
            return Reply(message: failure(message, .invalidRequest))
        }
        switch supervisor.writeTerminal(runtime: runtime, client: connection.id, bytes: data) {
        case .failure(let code):
            return Reply(message: failure(message, code))
        case .success:
            return Reply(
                message: WorkspaceControlResponseFrame(
                    id: message.id,
                    ok: true,
                    payload: .terminalInput(.init(runtime: runtime))
                )
            )
        }
    }

    private func acquire(
        _ fields: WorkspaceControlRequestPayload.RuntimeRef,
        request message: WorkspaceControlRequestFrame,
        connection: WorkspaceControlConnection
    ) -> Reply {
        guard let runtime = fields.runtime else {
            return Reply(message: failure(message, .invalidRequest))
        }
        switch supervisor.acquireTerminalInput(runtime: runtime, client: connection.id) {
        case .failure(let code):
            return Reply(message: failure(message, code))
        case .success:
            return Reply(
                message: WorkspaceControlResponseFrame(
                    id: message.id,
                    ok: true,
                    payload: .acquireTerminalInput(.init(runtime: runtime, inputOwner: true))
                )
            )
        }
    }

    private func release(
        _ fields: WorkspaceControlRequestPayload.RuntimeRef,
        request message: WorkspaceControlRequestFrame,
        connection: WorkspaceControlConnection
    ) -> Reply {
        guard let runtime = fields.runtime else {
            return Reply(message: failure(message, .invalidRequest))
        }
        switch supervisor.releaseTerminalInput(runtime: runtime, client: connection.id) {
        case .failure(let code):
            return Reply(message: failure(message, code))
        case .success:
            return Reply(
                message: WorkspaceControlResponseFrame(
                    id: message.id,
                    ok: true,
                    payload: .releaseTerminalInput(.init(runtime: runtime, inputOwner: false))
                )
            )
        }
    }

    private func resize(
        _ fields: WorkspaceControlRequestPayload.Resize,
        request message: WorkspaceControlRequestFrame,
        connection: WorkspaceControlConnection
    ) -> Reply {
        guard let runtime = fields.runtime, let rows = fields.rows, let columns = fields.columns else {
            return Reply(message: failure(message, .invalidRequest))
        }
        switch supervisor.resizeTerminal(runtime: runtime, client: connection.id, rows: rows, columns: columns) {
        case .failure(let code):
            return Reply(message: failure(message, code))
        case .success:
            return Reply(
                message: WorkspaceControlResponseFrame(
                    id: message.id,
                    ok: true,
                    payload: .resizeTerminal(.init(runtime: runtime, rows: rows, columns: columns))
                )
            )
        }
    }

    /// Internal for direct-handler tests: exercises the
    /// wire-to-supervisor wiring without socket peer authentication.
    func cancel(_ message: WorkspaceControlRequestFrame) -> WorkspaceControlResponseFrame {
        guard case .cancelRuntime(let fields) = message.payload else {
            return failure(message, .invalidRequest)
        }
        switch CancelRuntimePayload.parse(fields) {
        case .failure(let code):
            return failure(message, code)
        case .success(let payload):
            return cancelCore(payload, request: message)
        }
    }

    private func cancelCore(
        _ payload: CancelRuntimePayload,
        request: WorkspaceControlRequestFrame
    ) -> WorkspaceControlResponseFrame {
        switch supervisor.cancel(runtime: payload.runtime) {
        case .success:
            return WorkspaceControlResponseFrame(
                id: request.id,
                ok: true,
                payload: .cancelRuntime(.init(runtime: payload.runtime))
            )
        case .failure(let error):
            return failure(request, workspaceControlCode(error))
        }
    }

    private func close(
        _ message: WorkspaceControlRequestFrame,
        connection: WorkspaceControlConnection
    ) -> Reply {
        // The child dies during `close`, and its exit is on the terminal
        // stream before this call returns. Tell the other clients first so
        // they report the close instead of the signal.
        announceClosed(excluding: connection.id)
        let result = supervisor.close()
        let closed = supervisor.snapshot.phase == .closed
        let response: WorkspaceControlResponseFrame
        switch result {
        case .success where closed:
            response = WorkspaceControlResponseFrame(
                id: message.id,
                ok: true,
                payload: .closeWorkspace(.init(
                    workspace: supervisor.id.rawValue,
                    host: hostID.rawValue,
                    phase: WorkspaceLifecycle.closed.rawValue,
                    project: supervisor.snapshot.originalPath.rawValue,
                    attached: 0
                ))
            )
        case .failure(let error):
            response = failure(message, workspaceControlCode(error), detail: workspaceControlDetail(error))
        case .success:
            response = failure(message, .workspaceClosed)
        }
        return Reply(message: response, retire: closed)
    }

    private func failure(
        _ message: WorkspaceControlRequestFrame,
        _ code: WorkspaceControlCode,
        detail: String? = nil
    ) -> WorkspaceControlResponseFrame {
        WorkspaceControlResponseFrame.failure(request: message, code: code, detail: detail)
    }

    private func announceClosed(excluding: UUID?) {
        let others = registry.withLock { state in
            Array(state.connections.values.filter { $0.id != excluding })
        }
        let event = WorkspaceControlResponseFrame(
            ok: true,
            payload: .workspaceClosed(.init(
                workspace: supervisor.id.rawValue,
                host: hostID.rawValue,
                phase: WorkspaceLifecycle.closed.rawValue,
                project: supervisor.snapshot.originalPath.rawValue,
                attached: 0
            ))
        )
        for connection in others {
            _ = connection.send(event)
        }
    }

    private func retire(excluding: UUID?, notify: Bool) {
        principalAuthority.close()
        let snapshot: (first: Bool, others: [WorkspaceControlConnection]) = registry.withLock { state in
            if state.retired { return (false, []) }
            state.retired = true
            let others = state.connections.values.filter { $0.id != excluding }
            return (true, Array(others))
        }
        guard snapshot.first else { return }
        // Stop accept before client descriptors are closed so a new connection
        // cannot reuse a number this host still reads.
        _ = Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
        if notify {
            announceClosed(excluding: excluding)
        }
        for connection in snapshot.others {
            connection.interrupt()
        }
        if let current = registry.withLock({ state in
            state.connections.values.first { $0.id == excluding }
        }) {
            current.interrupt()
        }
        _ = WorkspaceControlSocket.unlinkOwnedSocket(endpoint.socketPath)
        if removeSocketDirectory {
            _ = socketDirectory.withCString { rmdir($0) }
        }
        _ = endpointFile.path.withCString { unlink($0) }
        gate.signal()
    }

    /// Launch-family arm of `operation`, without peer authentication.
    /// Direct `ensureTerminalRuntime` is a different entry and still gates
    /// inside its own lock acquisition.
    func testingDispatchLaunchFamily(
        _ message: WorkspaceControlRequestFrame
    ) -> WorkspaceControlResponseFrame {
        launchFamily(message).message
    }

    /// Holds `terminalEnsureLock` across `body`. A launch-family ensure
    /// blocks in `ensureCore` until `body` returns.
    func testingWithEnsureLockHeld(_ body: () throws -> Void) rethrows {
        terminalEnsureLock.lock()
        defer { terminalEnsureLock.unlock() }
        try body()
    }

    /// True once a launch-family ensure has reached `terminalEnsureLock`
    /// after the pre-parse phase gate. The timeout fails a missed arrival
    /// instead of hanging the caller.
    func testingWaitForEnsureLockArrival(timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if ensureLockArrivals.withLock({ $0 }) > 0 { return true }
            Thread.sleep(forTimeInterval: 0.001)
        }
        return false
    }

    /// Pushes a terminal frame the client must reject. The stream fails closed
    /// and the runtime is left running. Tests use this for the protocol-error
    /// raw-mode path; it is not a client operation.
    func testingInjectMalformedTerminalFrame() -> Bool {
        let message = WorkspaceControlResponseFrame(
            ok: true,
            payload: .terminalOutput(.init(runtime: UUID()))
        )
        let connections = registry.withLock { Array($0.connections.values) }
        guard connections.isEmpty == false else { return false }
        return connections.contains { $0.send(message) }
    }
}

func workspaceTerminalMessage(
    _ notice: TerminalNotice,
    runtime: UUID,
    exitReasons: Bool
) -> WorkspaceControlResponseFrame {
    switch notice {
    case .replayBegin(let batch, let truncated, let byteCount):
        WorkspaceControlResponseFrame(
            ok: true,
            payload: .terminalReplayBegin(.init(
                runtime: runtime,
                batch: batch,
                truncated: truncated,
                replayLength: byteCount
            ))
        )
    case .replay(let sequence, let bytes):
        WorkspaceControlResponseFrame(
            ok: true,
            payload: .terminalReplay(.init(
                runtime: runtime,
                sequence: sequence,
                bytes: TerminalBytesCodec.encode(bytes)
            ))
        )
    case .replayEnd(let batch):
        WorkspaceControlResponseFrame(
            ok: true,
            payload: .terminalReplayEnd(.init(runtime: runtime, batch: batch))
        )
    case .output(let sequence, let bytes):
        WorkspaceControlResponseFrame(
            ok: true,
            payload: .terminalOutput(.init(
                runtime: runtime,
                sequence: sequence,
                bytes: TerminalBytesCodec.encode(bytes)
            ))
        )
    case .inputOwner(let owned):
        WorkspaceControlResponseFrame(
            ok: true,
            payload: .terminalInputOwner(.init(runtime: runtime, inputOwner: owned))
        )
    case .window(let rows, let columns):
        WorkspaceControlResponseFrame(
            ok: true,
            payload: .terminalWindow(.init(runtime: runtime, rows: rows, columns: columns))
        )
    case .exited(let status, let timedOutAfter):
        WorkspaceControlResponseFrame(
            ok: true,
            payload: .runtimeExited(.init(
                runtime: runtime, running: false, exitStatus: status,
                timedOutAfter: exitReasons ? timedOutAfter : nil
            ))
        )
    case .overflow:
        WorkspaceControlResponseFrame(
            ok: true,
            payload: .terminalOverflow(.init(runtime: runtime))
        )
    }
}
#endif
