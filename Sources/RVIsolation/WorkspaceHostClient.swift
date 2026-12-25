#if os(macOS) || os(Linux)
import Foundation
import RVDomain
import RVIsolationCore
import Synchronization

enum LegacyTerminalEnsureLock {
    static var directoryPath: String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-terminal-ensure-\(getuid())", isDirectory: true)
            .path
    }

    static var lockPath: String {
        URL(fileURLWithPath: directoryPath)
            .appendingPathComponent("ensure.lock")
            .path
    }

    private static func acquire() -> OwnedDescriptor? {
        guard WorkspaceControlSocket.prepareDirectory(directoryPath) else { return nil }
        let path = lockPath
        guard let file = OwnedDescriptor(path.withCString {
            Foundation.open($0, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(S_IRUSR | S_IWUSR))
        }) else { return nil }
        var info = stat()
        guard fstat(file.raw, &info) == 0,
            info.st_uid == getuid(),
            (info.st_mode & S_IFMT) == S_IFREG,
            (info.st_mode & 0o077) == 0
        else {
            return nil
        }
        while flock(file.raw, LOCK_EX) != 0 {
            guard errno == EINTR else { return nil }
        }
        return file
    }

    static func withLock<Value>(_ body: () -> Value) -> Value? {
        guard let file = acquire() else { return nil }
        defer { _ = flock(file.raw, LOCK_UN) }
        return body()
    }
}

public enum WorkspaceClientFailure: Error, Sendable, Equatable {
    case disconnected
    case malformed
    /// The request exceeds the control-protocol bounds. Nothing was sent.
    case requestTooLarge
    case queueOverloaded
    case timedOut
    case incompatibleProtocol
    case unauthorizedClient
    case workspaceClosing
    case workspaceClosed
    case runtimeNotFound
    case invalidRequest
    /// `invalidRequest` with the host's reason (`rv box --verbose`).
    case invalidRequestBecause(String)
    /// The host reserves the operation for the prepare→permit→redeem
    /// ceremony and refused to execute it directly.
    case requiresOperatorPermit
    case resourceProfileUnavailable
    case resourceStagingFailed(String)
    case recoveryRequired
    case childTeardownFailed
    case runtimeLimit
    /// Close did not publish. `retainedImage` is the path of the retained
    /// disk image holding the agent's work; `reason` says why, and may be
    /// empty from an older host.
    case publishRejected(retainedImage: String, reason: String)
    case staleEndpoint
    case terminalUnavailable
    case terminalBusy
    case terminalLimit
    case terminalPrefixCommitted
}

/// One host-owned terminal event. `bytes` are raw PTY output, not text.
public struct WorkspaceTerminalEvent: Sendable, Equatable {
    public var runtime: UUID
    public var body: Body

    public enum Body: Sendable, Equatable {
        case replayBegin(batch: UUID, truncated: Bool, byteCount: Int)
        case replay(sequence: Int64, bytes: Data)
        case replayEnd(batch: UUID)
        case output(sequence: Int64, bytes: Data)
        case inputOwner(Bool)
        case window(rows: Int, columns: Int)
        /// `timedOutAfter`: the host's deadline in seconds, when that
        /// deadline stopped the runtime.
        case exited(Int32, timedOutAfter: UInt64? = nil)
        case overflow
    }
}

public enum WorkspaceTerminalRead: Sendable, Equatable {
    case event(WorkspaceTerminalEvent)
    /// The wait expired. The connection stays open.
    case waiting
}

/// Authenticated control client. It never receives workspace or runtime capabilities.
public final class WorkspaceClient: Sendable {
    private let endpoint: WorkspaceEndpoint
    /// Serializes every read, write, and close on `fd` before a terminal
    /// subscription. After that, the event reader is the only reader.
    private let io: Mutex<ClientState>
    private let writeLock = Mutex<Void>(())
    private let events = EventBoard()

    /// True when the host advertised `ensureTerminalRuntime`. Read from the
    /// Mutex-protected state so the Sendable client holds no mutable storage.
    var supportsEnsureTerminalRuntime: Bool {
        io.withLock { $0.supportsEnsureTerminalRuntime }
    }

    /// True when the host advertised `runtimeResourceProfilesV1`. Launch
    /// calls carrying a resource profile ID fail against hosts that lack it
    /// instead of silently running under the base fence.
    var supportsResourceProfiles: Bool {
        io.withLock { $0.supportsResourceProfiles }
    }

    var supportsIdentityAgentLaunch: Bool {
        io.withLock { $0.supportsIdentityAgentLaunch }
    }

    var supportsAgentCageLaunch: Bool {
        io.withLock { $0.supportsAgentCageLaunch }
    }

    var supportsMicroVMLaunch: Bool {
        io.withLock { $0.supportsMicroVMLaunch }
    }

    var supportsRuntimeTimeout: Bool {
        io.withLock { $0.supportsRuntimeTimeout }
    }

    private struct ClientState {
        var fd: Int32
        var open: Bool
        var supportsEnsureTerminalRuntime: Bool
        var supportsResourceProfiles: Bool
        var supportsIdentityAgentLaunch: Bool
        var supportsMicroVMLaunch: Bool = false
        var supportsAgentCageLaunch = false
        var supportsRuntimeTimeout: Bool = false
    }

    private init(fd: Int32, endpoint: WorkspaceEndpoint) {
        self.endpoint = endpoint
        self.io = Mutex(
            ClientState(
                fd: fd,
                open: true,
                supportsEnsureTerminalRuntime: false,
                supportsResourceProfiles: false,
                supportsIdentityAgentLaunch: false
            )
        )
    }

    deinit {
        io.withLock { closeLocked(&$0) }
    }

    public static func connect(
        _ endpoint: WorkspaceEndpoint
    ) -> Result<WorkspaceClient, WorkspaceClientFailure> {
        guard endpoint.uid == UInt32(getuid()) else { return .failure(.unauthorizedClient) }
        guard let identity = WorkspaceControlSocket.identity(endpoint.socketPath),
            identity.device == endpoint.socketDevice,
            identity.inode == endpoint.socketInode
        else {
            return .failure(.staleEndpoint)
        }
        let connection: OwnedDescriptor?
        switch WorkspaceControlSocket.connect(
            path: endpoint.socketPath,
            timeout: WorkspaceControlLimits.connectTimeoutSeconds
        ) {
        case .failure(.timedOut):
            return .failure(.timedOut)
        case .failure:
            return .failure(.disconnected)
        case .success(let connected):
            connection = OwnedDescriptor(connected)
        }
        guard let connection else { return .failure(.disconnected) }
        guard let after = WorkspaceControlSocket.identity(endpoint.socketPath),
            after == identity
        else {
            return .failure(.staleEndpoint)
        }
        // Authenticate the live host before disclosing the endpoint owner token.
        guard let peer = WorkspaceHostPeer.evidence(connection.raw), peer.componentRole == .workspaceHost else {
            return .failure(.unauthorizedClient)
        }
        let client = WorkspaceClient(fd: connection.release(), endpoint: endpoint)
        switch client.hello() {
        case .failure(let error):
            client.finish()
            return .failure(error)
        case .success(let message):
            guard message.ok == true,
                case .hello(let hello) = message.payload,
                hello.host == endpoint.host.rawValue,
                hello.workspace == endpoint.workspace
            else {
                client.finish()
                return .failure(.staleEndpoint)
            }
            switch client.negotiateCapabilities() {
            case .failure(let error):
                client.finish()
                return .failure(error)
            case .success(let features):
                client.io.withLock {
                    $0.supportsEnsureTerminalRuntime = features.contains(
                        WorkspaceControlFeature.ensureTerminalRuntime
                    )
                    $0.supportsIdentityAgentLaunch = features.contains(
                        WorkspaceControlFeature.identityAgentLaunchV1
                    )
                    $0.supportsResourceProfiles = features.contains(
                        WorkspaceControlFeature.runtimeResourceProfilesV1
                    )
                    $0.supportsMicroVMLaunch = features.contains(
                        WorkspaceControlFeature.microVMLaunchV1
                    )
                    $0.supportsAgentCageLaunch = features.contains(
                        WorkspaceControlFeature.agentCageLaunchV1
                    )
                    $0.supportsRuntimeTimeout = features.contains(
                        WorkspaceControlFeature.runtimeTimeoutV1
                    )
                }
                client.events.setSupportsReplayBatches(
                    features.contains(WorkspaceControlFeature.terminalReplayBatchesV1)
                )
            }
            return .success(client)
        }
    }

    public func ping() -> Result<Void, WorkspaceClientFailure> {
        transact(.ping, timeout: WorkspaceControlLimits.describeTimeoutSeconds).map { _ in () }
    }

    public func describe() -> Result<WorkspaceDescription, WorkspaceClientFailure> {
        switch transact(.describeWorkspace, timeout: WorkspaceControlLimits.describeTimeoutSeconds) {
        case .failure(let error):
            return .failure(error)
        case .success(let message):
            return description(message)
        }
    }

    public func listRuntimes() -> Result<[WorkspaceRuntimeReport], WorkspaceClientFailure> {
        switch transact(.listRuntimes, timeout: WorkspaceControlLimits.describeTimeoutSeconds) {
        case .failure(let error):
            return .failure(error)
        case .success(let message):
            guard case .listRuntimes(let list) = message.payload else {
                return .failure(.malformed)
            }
            return .success(list.runtimes ?? [])
        }
    }

    /// Step 8 (F2): the wire carries hook protocol selection only.
    /// Caller-provided staging tags are unrepresentable: there is no
    /// parameter for them, and the server stages no filtered credentials
    /// on this path. Credential selection is definition-derived only.
    public func launchRuntime(
        executable: String,
        arguments: [String] = [],
        hookHost: HookHost? = nil,
        terminalRows: Int? = nil,
        terminalColumns: Int? = nil,
        resourceProfileID: String? = nil,
        microVM: MicroVMLaunchOptions? = nil,
        agentCage: Bool = false,
        timeoutSeconds: UInt64? = nil
    ) -> Result<WorkspaceRuntimeReport, WorkspaceClientFailure> {
        guard WorkspaceControlCodec.launchFits(executable: executable, arguments: arguments) else {
            return .failure(.requestTooLarge)
        }
        guard WorkspaceControlCodec.timeoutFits(timeoutSeconds) else {
            return .failure(.invalidRequest)
        }
        // An older host would refuse the field as malformed, and a host that
        // ignored it would run without the deadline; say why instead.
        if timeoutSeconds != nil, supportsRuntimeTimeout == false {
            return .failure(.incompatibleProtocol)
        }
        guard WorkspaceControlCodec.resourceProfileIDFits(resourceProfileID) else {
            return .failure(.invalidRequest)
        }
        if resourceProfileID != nil, supportsResourceProfiles == false {
            return .failure(.incompatibleProtocol)
        }
        // An older host refuses the unknown field as malformed; say why.
        if microVM != nil, supportsMicroVMLaunch == false {
            return .failure(.incompatibleProtocol)
        }
        if agentCage, supportsAgentCageLaunch == false {
            return .failure(.incompatibleProtocol)
        }
        var fields = WorkspaceControlRequestPayload.Launch(
            executable: executable,
            arguments: arguments,
            resourceProfileID: resourceProfileID,
            microvm: microVM,
            agentCage: agentCage ? true : nil,
            hook: hookHost?.rawValue,
            timeoutSeconds: timeoutSeconds
        )
        switch (terminalRows, terminalColumns) {
        case (nil, nil):
            break
        case let (rows?, columns?) where TerminalStreamLimits.accepts(rows: rows, columns: columns):
            fields.io = "terminal"
            fields.rows = rows
            fields.columns = columns
        default:
            return .failure(.invalidRequest)
        }
        let message = WorkspaceControlRequestFrame(id: UUID(), payload: .launchRuntime(fields))
        switch transact(message, timeout: WorkspaceControlLimits.launchTimeoutSeconds) {
        case .failure(let error):
            return .failure(error)
        case .success(let reply):
            return launchReport(reply, createdDefault: true)
        }
    }

    /// Selects a named definition in the authoritative host's operator configuration.
    /// The client supplies no executable, hook, resource profile or principal.
    public func launchAgentRuntime(
        definitionID: String,
        arguments: [String] = [],
        terminalRows: Int? = nil,
        terminalColumns: Int? = nil
    ) -> Result<WorkspaceRuntimeReport, WorkspaceClientFailure> {
        guard WorkspaceControlCodec.agentDefinitionIDFits(definitionID) else {
            return .failure(.invalidRequest)
        }
        guard WorkspaceControlCodec.launchFits(executable: "", arguments: arguments) else {
            return .failure(.requestTooLarge)
        }
        let message = WorkspaceControlRequestFrame(
            id: UUID(),
            payload: .launchAgentRuntime(.init(
                agentDefinitionID: definitionID,
                arguments: arguments
            ))
        )
        return launchIdentityRuntime(message, rows: terminalRows, columns: terminalColumns)
    }

    /// Explicit custom identity selection. The host creates an ad-hoc definition;
    /// executable names cannot select named authority or credential bindings.
    public func launchCustomRuntime(
        executable: String,
        arguments: [String] = [],
        expectedContentDigestSHA256: String,
        terminalRows: Int? = nil,
        terminalColumns: Int? = nil
    ) -> Result<WorkspaceRuntimeReport, WorkspaceClientFailure> {
        guard executable.hasPrefix("/"),
            IsolatedCommand(executable: executable, arguments: arguments) != nil,
            WorkspaceControlCodec.customDefinitionDigestFits(expectedContentDigestSHA256)
        else {
            return .failure(.invalidRequest)
        }
        guard WorkspaceControlCodec.launchFits(executable: executable, arguments: arguments) else {
            return .failure(.requestTooLarge)
        }
        let message = WorkspaceControlRequestFrame(
            id: UUID(),
            payload: .launchCustomRuntime(.init(
                executable: executable,
                arguments: arguments,
                customDefinitionDigest: expectedContentDigestSHA256
            ))
        )
        return launchIdentityRuntime(message, rows: terminalRows, columns: terminalColumns)
    }

    private func launchIdentityRuntime(
        _ request: WorkspaceControlRequestFrame,
        rows: Int?,
        columns: Int?
    ) -> Result<WorkspaceRuntimeReport, WorkspaceClientFailure> {
        guard supportsIdentityAgentLaunch else { return .failure(.incompatibleProtocol) }
        var message = request
        switch (rows, columns) {
        case (nil, nil):
            break
        case let (rows?, columns?) where TerminalStreamLimits.accepts(rows: rows, columns: columns):
            switch message.payload {
            case .launchAgentRuntime(var fields):
                fields.io = "terminal"
                fields.rows = rows
                fields.columns = columns
                message.payload = .launchAgentRuntime(fields)
            case .launchCustomRuntime(var fields):
                fields.io = "terminal"
                fields.rows = rows
                fields.columns = columns
                message.payload = .launchCustomRuntime(fields)
            default:
                return .failure(.invalidRequest)
            }
        default:
            return .failure(.invalidRequest)
        }
        switch transact(message, timeout: WorkspaceControlLimits.launchTimeoutSeconds) {
        case .failure(let error):
            return .failure(error)
        case .success(let reply):
            return launchReport(reply, createdDefault: true)
        }
    }

    /// Ensures at least one running host-owned terminal exists. Concurrent
    /// callers are serialized by the host and receive the same runtime.
    ///
    /// Canonical-shell contract: when a running terminal exists it is
    /// returned regardless of the requested executable, arguments, hook,
    /// or profile — those select the command only when creating. A reused
    /// runtime keeps the grants it was created with. Callers that need a
    /// specific command must use `launchRuntime`.
    public func ensureTerminalRuntime(
        executable: String,
        arguments: [String] = [],
        hookHost: HookHost? = nil,
        terminalRows: Int,
        terminalColumns: Int,
        resourceProfileID: String? = nil
    ) -> Result<WorkspaceRuntimeReport, WorkspaceClientFailure> {
        guard executable.hasPrefix("/"),
            IsolatedCommand(executable: executable, arguments: arguments) != nil,
            TerminalStreamLimits.accepts(rows: terminalRows, columns: terminalColumns)
        else {
            return .failure(.invalidRequest)
        }
        guard WorkspaceControlCodec.launchFits(executable: executable, arguments: arguments) else {
            return .failure(.requestTooLarge)
        }
        guard WorkspaceControlCodec.resourceProfileIDFits(resourceProfileID) else {
            return .failure(.invalidRequest)
        }
        if resourceProfileID != nil, supportsResourceProfiles == false {
            return .failure(.incompatibleProtocol)
        }
        guard supportsEnsureTerminalRuntime else {
            return ensureTerminalRuntimeOnLegacyHost(
                executable: executable,
                arguments: arguments,
                hookHost: hookHost,
                terminalRows: terminalRows,
                terminalColumns: terminalColumns
            )
        }
        let message = WorkspaceControlRequestFrame(
            id: UUID(),
            payload: .ensureTerminalRuntime(.init(
                executable: executable,
                arguments: arguments,
                resourceProfileID: resourceProfileID,
                hook: hookHost?.rawValue,
                io: "terminal",
                rows: terminalRows,
                columns: terminalColumns
            ))
        )
        switch transact(message, timeout: WorkspaceControlLimits.launchTimeoutSeconds) {
        case .failure(let error):
            return .failure(error)
        case .success(let reply):
            guard case .ensureTerminalRuntime(let launched) = reply.payload,
                launched.terminal == true
            else {
                return .failure(.malformed)
            }
            return launchReport(launched, createdDefault: false)
        }
    }

    /// Shared launch-reply reading: a launch-family payload becomes the
    /// public report, or the reply is malformed.
    private func launchReport(
        _ reply: WorkspaceControlResponseFrame,
        createdDefault: Bool
    ) -> Result<WorkspaceRuntimeReport, WorkspaceClientFailure> {
        let launched: WorkspaceControlResponsePayload.Launch
        switch reply.payload {
        case .launchRuntime(let fields), .launchAgentRuntime(let fields),
            .launchCustomRuntime(let fields), .ensureTerminalRuntime(let fields):
            launched = fields
        default:
            return .failure(.malformed)
        }
        return launchReport(launched, createdDefault: createdDefault)
    }

    private func launchReport(
        _ launched: WorkspaceControlResponsePayload.Launch,
        createdDefault: Bool
    ) -> Result<WorkspaceRuntimeReport, WorkspaceClientFailure> {
        guard let runtime = launched.runtime, let running = launched.running else {
            return .failure(.malformed)
        }
        return .success(
            WorkspaceRuntimeReport(
                runtime: runtime,
                hook: launched.hook,
                running: running,
                terminal: launched.terminal ?? false,
                rows: launched.rows,
                columns: launched.columns,
                inputOwner: launched.inputOwner ?? false,
                created: launched.created ?? createdDefault
            )
        )
    }

    /// Subscribes this connection to a terminal. After the host drops the
    /// subscription for overflow (a `.overflow` event), call
    /// `resubscribeTerminal` to resume from replay, then re-acquire input if
    /// this client held it.
    public func subscribeTerminal(_ runtime: UUID) -> Result<Void, WorkspaceClientFailure> {
        // A prior client-side overflow would swallow this subscription's
        // output; clear the mark before the RPC so the fresh replay and
        // live frames are admitted. Queued backlog is untouched.
        events.clearOverflowed(runtime)
        let message = WorkspaceControlRequestFrame(
            id: UUID(),
            payload: .subscribeTerminal(.init(
                runtime: runtime,
                features: [
                    WorkspaceControlFeature.terminalWindowNoticesV1,
                    WorkspaceControlFeature.terminalReplayBatchesV1,
                    WorkspaceControlFeature.runtimeExitReasonV1,
                ]
            ))
        )
        let result = transact(
            message,
            timeout: WorkspaceControlLimits.launchTimeoutSeconds,
            beginStreaming: true
        )
        if case .success = result {
            startEventReader()
        }
        return result.map { _ in () }
    }

    /// Re-establishes a terminal subscription after the host dropped it for
    /// overflow. The host replays recent bytes, then live output resumes.
    /// Re-acquire input after this returns if the client held the lease.
    /// The TUI calls this automatically after `.overflow` and after a failed
    /// acquire on a believed-subscribed pane. Heartbeat probes use plain
    /// subscribe (read-only on healthy duplicates); a successful probe may
    /// briefly duplicate backlog with replay, which the flood context makes
    /// invisible.
    public func resubscribeTerminal(_ runtime: UUID) -> Result<Void, WorkspaceClientFailure> {
        switch unsubscribeTerminal(runtime) {
        case .failure(let error):
            return .failure(error)
        case .success:
            events.resetRuntime(runtime)
        }
        return subscribeTerminal(runtime)
    }

    public func unsubscribeTerminal(_ runtime: UUID) -> Result<Void, WorkspaceClientFailure> {
        let message = WorkspaceControlRequestFrame(
            id: UUID(),
            payload: .unsubscribeTerminal(.init(runtime: runtime))
        )
        return transact(message, timeout: WorkspaceControlLimits.describeTimeoutSeconds).map { _ in () }
    }

    public func acquireTerminalInput(_ runtime: UUID) -> Result<Void, WorkspaceClientFailure> {
        let message = WorkspaceControlRequestFrame(
            id: UUID(),
            payload: .acquireTerminalInput(.init(runtime: runtime))
        )
        return transact(message, timeout: WorkspaceControlLimits.describeTimeoutSeconds).map { _ in () }
    }

    public func releaseTerminalInput(_ runtime: UUID) -> Result<Void, WorkspaceClientFailure> {
        let message = WorkspaceControlRequestFrame(
            id: UUID(),
            payload: .releaseTerminalInput(.init(runtime: runtime))
        )
        return transact(message, timeout: WorkspaceControlLimits.describeTimeoutSeconds).map { _ in () }
    }

    public func writeTerminal(_ runtime: UUID, bytes: Data) -> Result<Void, WorkspaceClientFailure> {
        guard bytes.isEmpty == false, bytes.count <= TerminalStreamLimits.maximumInputBytes else {
            return .failure(.invalidRequest)
        }
        let message = WorkspaceControlRequestFrame(
            id: UUID(),
            payload: .terminalInput(.init(
                runtime: runtime,
                bytes: TerminalBytesCodec.encode(bytes)
            ))
        )
        return transact(message, timeout: WorkspaceControlLimits.describeTimeoutSeconds).map { _ in () }
    }

    public func resizeTerminal(
        _ runtime: UUID,
        rows: Int,
        columns: Int
    ) -> Result<Void, WorkspaceClientFailure> {
        guard TerminalStreamLimits.accepts(rows: rows, columns: columns) else {
            return .failure(.invalidRequest)
        }
        let message = WorkspaceControlRequestFrame(
            id: UUID(),
            payload: .resizeTerminal(.init(runtime: runtime, rows: rows, columns: columns))
        )
        return transact(message, timeout: WorkspaceControlLimits.describeTimeoutSeconds).map { _ in () }
    }

    public func nextTerminalEvent(
        timeout: TimeInterval
    ) -> Result<WorkspaceTerminalRead, WorkspaceClientFailure> {
        events.next(timeout: timeout).flatMap { message in
            guard let message else { return .success(.waiting) }
            if message.operation == .workspaceClosed {
                return .failure(.workspaceClosed)
            }
            guard let event = workspaceTerminalEvent(message) else {
                return .failure(.malformed)
            }
            return .success(.event(event))
        }
    }

    public func cancelRuntime(_ runtime: UUID) -> Result<Void, WorkspaceClientFailure> {
        let message = WorkspaceControlRequestFrame(
            id: UUID(),
            payload: .cancelRuntime(.init(runtime: runtime))
        )
        return transact(message, timeout: WorkspaceControlLimits.launchTimeoutSeconds).map { _ in () }
    }

    public func closeWorkspace() -> Result<WorkspaceDescription, WorkspaceClientFailure> {
        switch transact(.closeWorkspace, timeout: WorkspaceControlLimits.closeTimeoutSeconds) {
        case .failure(let error):
            return .failure(error)
        case .success(let message):
            return description(message)
        }
    }

    public func detach() -> Result<Void, WorkspaceClientFailure> {
        let result = transact(.detach, timeout: WorkspaceControlLimits.describeTimeoutSeconds)
        finish()
        return result.map { _ in () }
    }

    /// Blocks until the host reports that the workspace closed.
    public func watchClose(
        timeout: TimeInterval = WorkspaceControlLimits.closeTimeoutSeconds
    ) -> Result<WorkspaceDescription, WorkspaceClientFailure> {
        if events.isStreaming { return .failure(.invalidRequest) }
        return io.withLock { state in
            let deadline = Date().addingTimeInterval(timeout)
            while true {
                let remain = deadline.timeIntervalSinceNow
                if remain <= 0 {
                    closeLocked(&state)
                    return .failure(.timedOut)
                }
                switch readFrame(state: &state, timeout: remain) {
                case .failure(let error):
                    return .failure(error)
                case .success(let message):
                    switch message.closeNotice {
                    case .none, .closing:
                        continue
                    case .closed:
                        return description(message)
                    case .failed:
                        closeLocked(&state)
                        return .failure(.disconnected)
                    }
                }
            }
        }
    }

    private func hello() -> Result<WorkspaceControlResponseFrame, WorkspaceClientFailure> {
        let message = WorkspaceControlRequestFrame(
            id: UUID(),
            payload: .hello(.init(token: endpoint.ownerToken))
        )
        return transact(message, timeout: WorkspaceControlLimits.connectTimeoutSeconds)
    }

    private func negotiateCapabilities() -> Result<[String], WorkspaceClientFailure> {
        Self.negotiatedFeatures(
            from: transact(.capabilities, timeout: WorkspaceControlLimits.describeTimeoutSeconds)
        )
    }

    /// Maps a capabilities RPC to its feature list. Older persistent hosts
    /// reject the operation with `invalidRequest`; they remain usable through
    /// the serialized ensure fallback below.
    static func negotiatedFeatures(
        from result: Result<WorkspaceControlResponseFrame, WorkspaceClientFailure>
    ) -> Result<[String], WorkspaceClientFailure> {
        switch result {
        case .failure(.invalidRequest):
            return .success([])
        case .failure(let error):
            return .failure(error)
        case .success(let message):
            guard case .capabilities(let capabilities) = message.payload,
                message.ok == true
            else {
                return .failure(.malformed)
            }
            return .success(capabilities.features ?? [])
        }
    }

    /// Forces the legacy ensure path for tests. Production sets this once
    /// from the capabilities negotiation in `connect`.
    func testingSetSupportsEnsureTerminalRuntime(_ value: Bool) {
        io.withLock { $0.supportsEnsureTerminalRuntime = value }
    }

    private func ensureTerminalRuntimeOnLegacyHost(
        executable: String,
        arguments: [String],
        hookHost: HookHost?,
        terminalRows: Int,
        terminalColumns: Int
    ) -> Result<WorkspaceRuntimeReport, WorkspaceClientFailure> {
        let fallback = LegacyTerminalEnsureLock.withLock {
            switch listRuntimes() {
            case .failure(let error):
                return Result<WorkspaceRuntimeReport, WorkspaceClientFailure>.failure(error)
            case .success(let runtimes):
                if let existing = runtimes
                    .filter({ $0.running && $0.terminal })
                    .sorted(by: { $0.runtime.uuidString < $1.runtime.uuidString })
                    .first
                {
                    return .success(existing)
                }
                return launchRuntime(
                    executable: executable,
                    arguments: arguments,
                    hookHost: hookHost,
                    terminalRows: terminalRows,
                    terminalColumns: terminalColumns
                )
            }
        }
        return fallback ?? .failure(.timedOut)
    }

    private func transact(
        _ payload: WorkspaceControlRequestPayload,
        timeout: TimeInterval
    ) -> Result<WorkspaceControlResponseFrame, WorkspaceClientFailure> {
        let message = WorkspaceControlRequestFrame(id: UUID(), payload: payload)
        return transact(message, timeout: timeout)
    }

    private func transact(
        _ message: WorkspaceControlRequestFrame,
        timeout: TimeInterval,
        beginStreaming: Bool = false
    ) -> Result<WorkspaceControlResponseFrame, WorkspaceClientFailure> {
        if events.isStreaming {
            return streamingTransact(message, timeout: timeout)
        }
        guard let rpc = rpcTransact(message, timeout: timeout, beginStreaming: beginStreaming) else {
            return streamingTransact(message, timeout: timeout)
        }
        return rpc
    }

    /// Nil means a terminal reader owns the socket and the caller must retry
    /// on the streaming path. The request was not written.
    private func rpcTransact(
        _ message: WorkspaceControlRequestFrame,
        timeout: TimeInterval,
        beginStreaming: Bool
    ) -> Result<WorkspaceControlResponseFrame, WorkspaceClientFailure>? {
        // Encode fails only when the frame exceeds `maxBodyBytes`. Nothing
        // was sent; this is a local size refusal, not a host rejection.
        guard let body = WorkspaceControlCodec.encodeRequest(message) else { return .failure(.requestTooLarge) }
        let requestID = message.id
        return io.withLock { state in
            if events.isStreaming { return nil }
            guard state.open, state.fd >= 0 else { return .failure(.disconnected) }
            guard WorkspaceControlSocket.writeFrame(fd: state.fd, body: body) else {
                closeLocked(&state)
                return .failure(.disconnected)
            }
            let deadline = Date().addingTimeInterval(timeout)
            while true {
                let remain = deadline.timeIntervalSinceNow
                if remain <= 0 {
                    closeLocked(&state)
                    return .failure(.timedOut)
                }
                switch readFrame(state: &state, timeout: remain) {
                case .failure(let error):
                    return .failure(error)
                case .success(let reply):
                    if reply.id != requestID, let notice = reply.closeNotice {
                        if notice == .closing { continue }
                        closeLocked(&state)
                        return .failure(Self.streamEnd(notice))
                    }
                    guard reply.id == requestID else {
                        closeLocked(&state)
                        return .failure(.malformed)
                    }
                    let interpreted = interpret(reply)
                    if beginStreaming, case .success = interpreted {
                        events.armStreaming()
                    }
                    return interpreted
                }
            }
        }
    }

    private func streamingTransact(
        _ message: WorkspaceControlRequestFrame,
        timeout: TimeInterval
    ) -> Result<WorkspaceControlResponseFrame, WorkspaceClientFailure> {
        // Encode fails only when the frame exceeds `maxBodyBytes`. Nothing
        // was sent; this is a local size refusal, not a host rejection.
        guard let requestID = message.id else {
            return .failure(.malformed)
        }
        guard let body = WorkspaceControlCodec.encodeRequest(message) else {
            return .failure(.requestTooLarge)
        }
        let waiter = ReplyWaiter()
        if events.register(requestID, waiter: waiter) == false {
            return .failure(events.failure ?? .disconnected)
        }
        // Read under `writeLock`, which every close takes: a descriptor read
        // before it could be closed, and its number reused, by the write.
        let wrote = writeLock.withLock { _ -> Bool in
            let fd = io.withLock { $0.open ? $0.fd : -1 }
            return fd >= 0 && WorkspaceControlSocket.writeFrame(fd: fd, body: body)
        }
        guard wrote else {
            events.fail(requestID, .disconnected)
            failStream(.disconnected)
            return .failure(.disconnected)
        }
        let result = waiter.wait(timeout: timeout)
        if case .failure(.timedOut) = result {
            events.fail(requestID, .timedOut)
            failStream(.timedOut)
        }
        return result
    }

    /// How a connection ends once a close has. A failed close leaves the
    /// workspace unclosed with its runtimes stopped, so this client is only
    /// disconnected; the one that asked gets the reason.
    static func streamEnd(_ notice: WorkspaceControlResponseFrame.CloseNotice) -> WorkspaceClientFailure {
        notice == .closed ? .workspaceClosed : .disconnected
    }

    private func startEventReader() {
        guard events.claimReader() else { return }
        let thread = Thread { [self] in
            self.readEvents()
        }
        thread.name = "rv-workspace-terminal"
        thread.start()
    }

    private func readEvents() {
        // The reader blocks outside every lock, so it reads its own copy: a
        // close elsewhere cannot leave it on a number another open reused.
        // `closeLocked` shuts the socket down, which wakes it.
        let copy = io.withLock { state -> OwnedDescriptor? in
            guard state.open else { return nil }
            return OwnedDescriptor(duplicating: state.fd)
        }
        guard let copy else {
            failStream(.disconnected)
            return
        }
        while true {
            switch WorkspaceControlSocket.readFrame(fd: copy.raw, timeout: nil) {
            case .failure:
                failStream(.disconnected)
                return
            case .success(let data):
                switch WorkspaceControlCodec.decodeResponse(data) {
                case .incompatible:
                    failStream(.incompatibleProtocol)
                    return
                case .invalid:
                    failStream(.malformed)
                    return
                case .frame(let message):
                    if events.deliver(message) == false {
                        failStream(.malformed)
                        return
                    }
                    if let notice = message.closeNotice, notice != .closing {
                        failStream(Self.streamEnd(notice))
                        return
                    }
                }
            }
        }
    }

    private func failStream(_ error: WorkspaceClientFailure) {
        writeLock.withLock { _ in
            io.withLock { closeLocked(&$0) }
        }
        events.failAll(error)
    }

    /// Caller holds `io`. A broken frame closes the socket so the next call
    /// cannot pair a later reply with an earlier request.
    private func readFrame(
        state: inout ClientState,
        timeout: TimeInterval
    ) -> Result<WorkspaceControlResponseFrame, WorkspaceClientFailure> {
        guard state.open, state.fd >= 0 else { return .failure(.disconnected) }
        switch WorkspaceControlSocket.readFrame(fd: state.fd, timeout: timeout) {
        case .failure(.timedOut):
            closeLocked(&state)
            return .failure(.timedOut)
        case .failure:
            closeLocked(&state)
            return .failure(.disconnected)
        case .success(let data):
            switch WorkspaceControlCodec.decodeResponse(data) {
            case .incompatible:
                closeLocked(&state)
                return .failure(.incompatibleProtocol)
            case .invalid:
                closeLocked(&state)
                return .failure(.malformed)
            case .frame(let message):
                return .success(message)
            }
        }
    }

    private func interpret(
        _ message: WorkspaceControlResponseFrame
    ) -> Result<WorkspaceControlResponseFrame, WorkspaceClientFailure> {
        guard message.ok != false else {
            guard let code = message.code else {
                return .failure(.malformed)
            }
            return .failure(clientFailure(code, detail: message.detail))
        }
        return .success(message)
    }

    private func description(
        _ message: WorkspaceControlResponseFrame
    ) -> Result<WorkspaceDescription, WorkspaceClientFailure> {
        let fields: WorkspaceControlResponsePayload.Workspace
        switch message.payload {
        case .describeWorkspace(let workspace), .closeWorkspace(let workspace),
            .workspaceClosed(let workspace):
            fields = workspace
        default:
            return .failure(.malformed)
        }
        guard let workspace = fields.workspace,
            let host = fields.host,
            let phase = fields.phase.flatMap(WorkspaceLifecycle.init(rawValue:)),
            let project = fields.project,
            let attached = fields.attached
        else {
            return .failure(.malformed)
        }
        return .success(
            WorkspaceDescription(
                host: WorkspaceHostID(rawValue: host),
                workspace: workspace,
                project: project,
                phase: phase,
                attached: attached
            )
        )
    }

    private func finish() {
        writeLock.withLock { _ in
            io.withLock { closeLocked(&$0) }
        }
    }

    /// Caller holds `io`.
    private func closeLocked(_ state: inout ClientState) {
        let fd = state.fd
        state.open = false
        state.fd = -1
        if fd >= 0 {
            _ = shutdown(fd, Int32(SHUT_RDWR))
            close(fd)
        }
    }
}

private func clientFailure(_ code: WorkspaceControlCode, detail: String?) -> WorkspaceClientFailure {
    switch code {
    case .workspaceClosing: .workspaceClosing
    case .workspaceClosed: .workspaceClosed
    case .runtimeNotFound: .runtimeNotFound
    case .invalidRequest: detail.map { .invalidRequestBecause($0) } ?? .invalidRequest
    case .requiresOperatorPermit: .requiresOperatorPermit
    case .resourceProfileUnavailable: .resourceProfileUnavailable
    case .resourceStagingFailed: .resourceStagingFailed(detail ?? "unknown grant")
    case .incompatibleProtocol: .incompatibleProtocol
    case .unauthorizedClient: .unauthorizedClient
    case .recoveryRequired: .recoveryRequired
    case .childTeardownFailed: .childTeardownFailed
    case .runtimeLimit: .runtimeLimit
    case .publishRejected:
        .publishRejected(
            retainedImage: workspacePublishRejectedDetail(detail).image,
            reason: workspacePublishRejectedDetail(detail).reason
        )
    case .terminalUnavailable: .terminalUnavailable
    case .terminalBusy: .terminalBusy
    case .terminalLimit: .terminalLimit
    case .terminalPrefixCommitted: .terminalPrefixCommitted
}
}

final class ReplyWaiter: Sendable {
    private let group = DispatchGroup()
    private let state = Mutex<State>(State())

    private struct State {
        var message: WorkspaceControlResponseFrame?
        var failure: WorkspaceClientFailure?
    }

    init() {
        group.enter()
    }

    func succeed(_ message: WorkspaceControlResponseFrame) {
        settle(message: message, failure: nil)
    }

    func fail(_ error: WorkspaceClientFailure) {
        settle(message: nil, failure: error)
    }

    /// First settle wins and balances the initial `enter`.
    private func settle(message: WorkspaceControlResponseFrame?, failure: WorkspaceClientFailure?) {
        let first = state.withLock { state -> Bool in
            if state.message != nil || state.failure != nil { return false }
            state.message = message
            state.failure = failure
            return true
        }
        if first {
            group.leave()
        }
    }

    func wait(timeout: TimeInterval) -> Result<WorkspaceControlResponseFrame, WorkspaceClientFailure> {
        _ = group.wait(timeout: .now() + timeout)
        return state.withLock { state -> Result<WorkspaceControlResponseFrame, WorkspaceClientFailure> in
            if let message = state.message {
                return message.ok == false
                    ? .failure(message.code.map { clientFailure($0, detail: message.detail) } ?? .malformed)
                    : .success(message)
            }
            if let failure = state.failure {
                return .failure(failure)
            }
            return .failure(.timedOut)
        }
    }
}

// NSCondition is load-bearing: `next(timeout:)` waits on a multi-predicate
// queue (messages/failed) with broadcast wakeups, and the client API is
// synchronous. Mutex has no condition wait; an async rewrite is out of scope.
final class EventBoard: @unchecked Sendable {
    /// One replay plus one live queue across all subscribed runtimes.
    static let queueLimit = TerminalStreamLimits.replayBytes + TerminalStreamLimits.subscriberQueueBytes
    static let runtimeLimit = TerminalStreamLimits.subscriberQueueBytes
    /// Leave room for one owner, overflow, and exit notice per host runtime.
    /// A healthy PTY can emit hundreds of short frames before its consumer
    /// wakes. The byte cap still bounds bulk output; reserve 320 slots for
    /// replay begin/end, owner, overflow, and exit notices across the
    /// 64-runtime envelope (five control notices per runtime).
    static let outputFrameLimit = 704
    /// Tiny output frames and control notices must not grow without bound.
    static let frameLimit = 1_024

    static func payloadBytes(_ message: WorkspaceControlResponseFrame) -> Int {
        let encoded: String?
        switch message.payload {
        case .terminalReplay(let chunk), .terminalOutput(let chunk):
            encoded = chunk.bytes
        default:
            encoded = nil
        }
        guard let encoded else { return 0 }
        guard let data = TerminalBytesCodec.decode(
            encoded,
            maximum: TerminalStreamLimits.readChunkBytes
        ) else {
            return queueLimit + 1
        }
        return data.count
    }

    private let condition = NSCondition()
    private var streaming = false
    private var readerClaimed = false
    private var failed: WorkspaceClientFailure?
    /// The host has started to close the workspace.
    private var closing = false
    private var waiters: [UUID: ReplyWaiter] = [:]
    private var messages: [WorkspaceControlResponseFrame] = []
    private var queuedBytes = 0
    private var runtimeBytes: [UUID: Int] = [:]
    private var overflowed: Set<UUID> = []
    private var replayBatches: [UUID: (id: UUID, remaining: Int)] = [:]
    /// False when the host predates replay-batch framing: unframed replay
    /// content is admitted as plain output instead of failing the batch.
    /// Strict by default; `connect` sets it from negotiated features.
    /// Written under the condition lock (read by the event reader thread).
    var supportsReplayBatches = true

    /// Records the negotiated replay-framing support. Lock-guarded: the
    /// event reader consults the flag on every replay frame.
    func setSupportsReplayBatches(_ value: Bool) {
        condition.lock()
        supportsReplayBatches = value
        condition.unlock()
    }
    private var lastServedRuntime: UUID?

    var queuedTerminalBytes: Int {
        condition.lock()
        let value = queuedBytes
        condition.unlock()
        return value
    }

    var queuedTerminalFrames: Int {
        condition.lock()
        let value = messages.count
        condition.unlock()
        return value
    }

    func queuedTerminalBytes(for runtime: UUID) -> Int {
        condition.lock()
        let value = runtimeBytes[runtime] ?? 0
        condition.unlock()
        return value
    }

    func hasOverflowNotice(for runtime: UUID) -> Bool {
        condition.lock()
        let value = messages.contains {
            $0.payload.runtime == runtime && $0.operation == .terminalOverflow
        }
        condition.unlock()
        return value
    }

    var isStreaming: Bool {
        condition.lock()
        let value = streaming
        condition.unlock()
        return value
    }

    var failure: WorkspaceClientFailure? {
        condition.lock()
        let value = failed
        condition.unlock()
        return value
    }

    func armStreaming() {
        condition.lock()
        streaming = true
        condition.unlock()
    }

    func claimReader() -> Bool {
        condition.lock()
        if readerClaimed {
            condition.unlock()
            return false
        }
        readerClaimed = true
        condition.unlock()
        return true
    }

    func register(_ id: UUID, waiter: ReplyWaiter) -> Bool {
        condition.lock()
        if streaming == false || failed != nil {
            condition.unlock()
            return false
        }
        waiters[id] = waiter
        condition.unlock()
        return true
    }

    func fail(_ id: UUID, _ error: WorkspaceClientFailure) {
        condition.lock()
        let waiter = waiters.removeValue(forKey: id)
        condition.unlock()
        waiter?.fail(error)
    }

    /// A new subscription starts a fresh replay epoch. Drop any bytes or
    /// overflow notice from the previous subscription before its reply arrives.
    func resetRuntime(_ runtime: UUID) {
        condition.lock()
        messages.removeAll { $0.payload.runtime == runtime }
        queuedBytes -= runtimeBytes.removeValue(forKey: runtime) ?? 0
        overflowed.remove(runtime)
        replayBatches.removeValue(forKey: runtime)
        condition.unlock()
    }

    /// Clears only the swallow-output mark, keeping queued frames and replay
    /// tracking intact. Every (re)subscribe calls this before its RPC so a
    /// previously poisoned board admits the fresh replay and live output.
    /// Safe on healthy subscriptions: their queued backlog is untouched and
    /// an in-flight replay batch keeps its exact accounting.
    func clearOverflowed(_ runtime: UUID) {
        condition.lock()
        overflowed.remove(runtime)
        condition.unlock()
    }

    /// False when the frame is neither a matching reply nor a terminal event.
    func deliver(_ message: WorkspaceControlResponseFrame) -> Bool {
        condition.lock()
        guard failed == nil else {
            condition.unlock()
            return false
        }
        if let id = message.id, let waiter = waiters.removeValue(forKey: id) {
            condition.unlock()
            waiter.succeed(message)
            return true
        }
        if let notice = message.closeNotice {
            if notice == .closing { closing = true }
            condition.unlock()
            return true
        }
        guard workspaceTerminalEvent(message) != nil, let runtime = message.payload.runtime else {
            condition.unlock()
            return false
        }
        let accepted: Bool
        var invalidBatch = false
        switch message.payload {
        case .terminalReplayBegin(let begin):
            // Once a runtime overflows, its batch is incomplete. Ignore any
            // remaining boundaries until a new subscription resets its queue.
            if overflowed.contains(runtime) {
                accepted = true
            } else if let batch = begin.batch, let byteCount = begin.replayLength,
                replayBatches[runtime] == nil
            {
                accepted = messages.count < EventBoard.frameLimit
                if accepted {
                    replayBatches[runtime] = (batch, byteCount)
                    messages.append(message)
                }
            } else {
                invalidBatch = true
                accepted = false
            }
        case .terminalReplay:
            if overflowed.contains(runtime) {
                accepted = true
            } else if supportsReplayBatches == false {
                // Legacy host: replay content arrives unframed. Admit it as
                // plain output; there is no batch to validate against.
                accepted = admitOutput(message, runtime: runtime)
            } else if var batch = replayBatches[runtime] {
                let weight = EventBoard.payloadBytes(message)
                if weight > 0, weight <= batch.remaining {
                    batch.remaining -= weight
                    replayBatches[runtime] = batch
                    accepted = admitOutput(message, runtime: runtime)
                } else {
                    invalidBatch = true
                    accepted = false
                }
            } else {
                invalidBatch = true
                accepted = false
            }
        case .terminalReplayEnd(let end):
            if overflowed.contains(runtime) {
                accepted = true
            } else if let batch = replayBatches[runtime], batch.id == end.batch,
                batch.remaining == 0
            {
                accepted = messages.count < EventBoard.frameLimit
                if accepted {
                    replayBatches.removeValue(forKey: runtime)
                    messages.append(message)
                }
            } else {
                invalidBatch = true
                accepted = false
            }
        case .terminalOutput:
            invalidBatch = replayBatches[runtime] != nil
            accepted = replayBatches[runtime] == nil && admitOutput(message, runtime: runtime)
        case .terminalOverflow:
            accepted = markOverflow(runtime)
        case .terminalInputOwner:
            // Only the latest occupancy state is useful to an attached view.
            messages.removeAll {
                $0.payload.runtime == runtime && $0.operation == .terminalInputOwner
            }
            accepted = messages.count < EventBoard.frameLimit
            if accepted { messages.append(message) }
        case .terminalWindow:
            // Only the latest actual dimensions are useful to an attached view.
            messages.removeAll {
                $0.payload.runtime == runtime && $0.operation == .terminalWindow
            }
            accepted = messages.count < EventBoard.frameLimit
            if accepted { messages.append(message) }
        case .runtimeExited:
            if closing {
                // The close stopped it; its outcome is on the way.
                accepted = true
            } else if messages.contains(where: {
                $0.payload.runtime == runtime && $0.operation == .runtimeExited
            }) == false {
                accepted = messages.count < EventBoard.frameLimit
                if accepted { messages.append(message) }
            } else {
                accepted = true
            }
        default:
            condition.unlock()
            return false
        }
        guard accepted else {
            if invalidBatch, markOverflow(runtime) {
                // One runtime sent an out-of-order replay frame. Drop only
                // its incomplete output; every other runtime's queued bytes
                // and all pending RPC waiters stay intact.
                condition.broadcast()
                condition.unlock()
                return true
            }
            condition.unlock()
            failAll(.queueOverloaded)
            return false
        }
        condition.broadcast()
        condition.unlock()
        return true
    }

    private static func isOutput(_ message: WorkspaceControlResponseFrame) -> Bool {
        message.operation == .terminalReplay
            || message.operation == .terminalOutput
    }

    /// Reserve room for the first output from a different runtime by dropping
    /// the largest queued stream and attributing that loss to its source.
    private func admitOutput(_ message: WorkspaceControlResponseFrame, runtime: UUID) -> Bool {
        if overflowed.contains(runtime) { return true }
        let weight = EventBoard.payloadBytes(message)
        guard weight > 0, weight <= EventBoard.runtimeLimit else {
            return markOverflow(runtime)
        }
        let runtimeTotal = (runtimeBytes[runtime] ?? 0).addingReportingOverflow(weight)
        guard runtimeTotal.overflow == false,
            runtimeTotal.partialValue <= EventBoard.runtimeLimit
        else {
            return markOverflow(runtime)
        }
        if canQueueOutput(weight: weight) == false, runtimeBytes[runtime] == nil {
            while canQueueOutput(weight: weight) == false,
                let victim = largestQueuedOutput(excluding: runtime)
            {
                guard markOverflow(victim) else { return false }
            }
        }
        guard canQueueOutput(weight: weight) else { return markOverflow(runtime) }
        messages.append(message)
        runtimeBytes[runtime] = runtimeTotal.partialValue
        queuedBytes += weight
        return true
    }

    private func canQueueOutput(weight: Int) -> Bool {
        let total = queuedBytes.addingReportingOverflow(weight)
        return total.overflow == false
            && total.partialValue <= EventBoard.queueLimit
            && messages.filter({ EventBoard.isOutput($0) }).count < EventBoard.outputFrameLimit
            && messages.count < EventBoard.frameLimit
    }

    private func largestQueuedOutput(excluding newcomer: UUID) -> UUID? {
        var frames: [UUID: Int] = [:]
        for message in messages where EventBoard.isOutput(message) {
            if let runtime = message.payload.runtime, runtime != newcomer {
                frames[runtime, default: 0] += 1
            }
        }
        return frames.keys.sorted { first, second in
            let firstBytes = runtimeBytes[first] ?? 0
            let secondBytes = runtimeBytes[second] ?? 0
            if firstBytes != secondBytes { return firstBytes > secondBytes }
            if frames[first] != frames[second] { return frames[first, default: 0] > frames[second, default: 0] }
            return first.uuidString < second.uuidString
        }.first
    }

    /// Lose only this runtime's incomplete output. Its exit/owner events and
    /// every other runtime's queued bytes remain available to the UI.
    private func markOverflow(_ runtime: UUID) -> Bool {
        messages.removeAll { message in
            guard message.payload.runtime == runtime else { return false }
            return EventBoard.isOutput(message)
                || message.operation == .terminalReplayBegin
                || message.operation == .terminalReplayEnd
        }
        queuedBytes -= runtimeBytes.removeValue(forKey: runtime) ?? 0
        replayBatches.removeValue(forKey: runtime)
        if overflowed.contains(runtime) { return true }
        guard messages.count < EventBoard.frameLimit else { return false }
        overflowed.insert(runtime)
        messages.append(
            WorkspaceControlResponseFrame(
                ok: true,
                payload: .terminalOverflow(.init(runtime: runtime))
            )
        )
        return true
    }

    func failAll(_ error: WorkspaceClientFailure) {
        condition.lock()
        if failed == nil { failed = error }
        let pending = waiters
        waiters.removeAll()
        condition.broadcast()
        condition.unlock()
        for waiter in pending.values {
            waiter.fail(error)
        }
    }

    func next(timeout: TimeInterval) -> Result<WorkspaceControlResponseFrame?, WorkspaceClientFailure> {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        while messages.isEmpty, failed == nil {
            if condition.wait(until: deadline) == false, messages.isEmpty, failed == nil {
                condition.unlock()
                return .success(nil)
            }
        }
        if let failed, failed == .queueOverloaded || failed == .malformed {
            condition.unlock()
            return .failure(failed)
        }
        if messages.isEmpty, let failed {
            condition.unlock()
            return .failure(failed)
        }
        let index = nextIndex()
        let message = messages.remove(at: index)
        lastServedRuntime = message.payload.runtime
        // Only output frames ever increment the byte budget (via
        // `admitOutput`); a control notice carrying bytes must not refund
        // bytes it never charged.
        let weight = EventBoard.isOutput(message) ? EventBoard.payloadBytes(message) : 0
        queuedBytes = max(0, queuedBytes - weight)
        if let runtime = message.payload.runtime, weight > 0 {
            let remainder = (runtimeBytes[runtime] ?? 0) - weight
            runtimeBytes[runtime] = remainder > 0 ? remainder : nil
        }
        condition.unlock()
        return .success(message)
    }

    /// Choose a runtime with a pending exit first, but drain its own earlier
    /// bytes before the exit. Otherwise rotate between runtime heads.
    private func nextIndex() -> Int {
        var heads: [Int] = []
        var seen: Set<UUID> = []
        let exiting = Set(messages.compactMap { message -> UUID? in
            message.operation == .runtimeExited ? message.payload.runtime : nil
        })
        for index in messages.indices {
            guard let runtime = messages[index].payload.runtime, seen.insert(runtime).inserted else {
                continue
            }
            heads.append(index)
        }
        let preferred = heads.filter { index in
            messages[index].payload.runtime.map(exiting.contains) == true
        }
        let candidates = preferred.isEmpty ? heads : preferred
        return candidates.first { messages[$0].payload.runtime != lastServedRuntime }
            ?? candidates.first
            ?? 0
    }
}

private func workspaceTerminalEvent(_ message: WorkspaceControlResponseFrame) -> WorkspaceTerminalEvent? {
    switch message.payload {
    case .terminalReplayBegin(let begin):
        guard let runtime = begin.runtime, let batch = begin.batch,
            let truncated = begin.truncated, let byteCount = begin.replayLength
        else { return nil }
        return WorkspaceTerminalEvent(
            runtime: runtime,
            body: .replayBegin(batch: batch, truncated: truncated, byteCount: byteCount)
        )
    case .terminalReplay(let chunk):
        guard let runtime = chunk.runtime, let sequence = chunk.sequence,
            let bytes = chunk.bytes,
            let data = TerminalBytesCodec.decode(bytes, maximum: TerminalStreamLimits.readChunkBytes)
        else { return nil }
        return WorkspaceTerminalEvent(runtime: runtime, body: .replay(sequence: sequence, bytes: data))
    case .terminalReplayEnd(let end):
        guard let runtime = end.runtime, let batch = end.batch else { return nil }
        return WorkspaceTerminalEvent(runtime: runtime, body: .replayEnd(batch: batch))
    case .terminalOutput(let chunk):
        guard let runtime = chunk.runtime, let sequence = chunk.sequence,
            let bytes = chunk.bytes,
            let data = TerminalBytesCodec.decode(bytes, maximum: TerminalStreamLimits.readChunkBytes)
        else { return nil }
        return WorkspaceTerminalEvent(runtime: runtime, body: .output(sequence: sequence, bytes: data))
    case .terminalInputOwner(let owner):
        guard let runtime = owner.runtime, let owned = owner.inputOwner else { return nil }
        return WorkspaceTerminalEvent(runtime: runtime, body: .inputOwner(owned))
    case .terminalWindow(let window):
        guard let runtime = window.runtime, let rows = window.rows,
            let columns = window.columns,
            TerminalStreamLimits.accepts(rows: rows, columns: columns)
        else { return nil }
        return WorkspaceTerminalEvent(runtime: runtime, body: .window(rows: rows, columns: columns))
    case .runtimeExited(let exited):
        guard let runtime = exited.runtime, let status = exited.exitStatus else { return nil }
        return WorkspaceTerminalEvent(
            runtime: runtime, body: .exited(status, timedOutAfter: exited.timedOutAfter)
        )
    case .terminalOverflow(let overflow):
        guard let runtime = overflow.runtime else { return nil }
        return WorkspaceTerminalEvent(runtime: runtime, body: .overflow)
    default:
        return nil
    }
}
#endif
