import Foundation
import RVDomain
import RVHistory
import RVHooks
import RVIPC
import RVPolicy
import RVService
#if canImport(XPC)
import RVXPC
#endif

public struct RoutedEvaluation: Sendable, Equatable {
    public let result: EvaluationResult
    public let path: EvaluationPath

    public init(result: EvaluationResult, path: EvaluationPath) {
        self.result = result
        self.path = path
    }
}

public struct ServiceClient: Sendable {
    let transport: (any ServiceTransport)?
    /// `events` long polls go here: a connection of their own, so a parked
    /// poll never shares a lock or a connection with owner actions.
    let eventsTransport: (any ServiceTransport)?
    private let door: GatedEvaluate
    private let store: AllowOnceStore
    private let home: HomeDirectory?
    private let clock: @Sendable () -> Date
    /// Whose name a daemon-down stop's `who` line asks (B1): this account's
    /// passwd first name. Tests set `.unknown` so a stop never carries the
    /// test machine's account name.
    package var stopOwner: OwnerName = .current
    /// Where a hook stop rvd caused is noted (`HookMissNotes`). Nil (tests,
    /// every non-hook client) notes nothing; `rv hook` sets the live writer.
    package var missNotes: (@Sendable (HookMissNote) -> Void)?

#if canImport(XPC)
    public init(
        transport: (any ServiceTransport)? = XPCServiceTransport(),
        session: EvaluateSession? = nil,
        store: AllowOnceStore? = nil,
        allowOnceDirectory: URL? = nil,
        home: HomeDirectory? = HomeDirectory.process(),
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(
            resolvedTransport: transport,
            session: session,
            store: store,
            allowOnceDirectory: allowOnceDirectory,
            home: home,
            clock: clock
        )
    }
#else
    /// Linux: rvd's Unix socket (peer-verified as the sibling `rvd`).
    public init(
        transport: (any ServiceTransport)? = ServiceClient.defaultLinuxTransport(),
        session: EvaluateSession? = nil,
        store: AllowOnceStore? = nil,
        allowOnceDirectory: URL? = nil,
        home: HomeDirectory? = HomeDirectory.process(),
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(
            resolvedTransport: transport,
            session: session,
            store: store,
            allowOnceDirectory: allowOnceDirectory,
            home: home,
            clock: clock
        )
    }
#endif

#if !canImport(XPC)
    public static func defaultLinuxTransport() -> (any ServiceTransport)? {
        #if os(Linux)
        UnixSocketServiceTransport.live()
        #else
        nil
        #endif
    }
#endif

    private init(
        resolvedTransport: (any ServiceTransport)?,
        session: EvaluateSession?,
        store: AllowOnceStore?,
        allowOnceDirectory: URL?,
        home: HomeDirectory?,
        clock: @escaping @Sendable () -> Date
    ) {
        self.transport = resolvedTransport
        self.eventsTransport = resolvedTransport?.longPollChannel()
        if let session {
            self.door = GatedEvaluate(session)
        } else {
            self.door = EvaluationWorld.assemble(home: home, snapshots: nil, catalog: nil)
        }
        self.store = Self.resolveStore(store: store, allowOnceDirectory: allowOnceDirectory, home: home)
        self.home = home
        self.clock = clock
    }

    /// Test seam: builds the fallback door from an explicit provider so tests can
    /// observe when the in-process session is constructed.
    package init(
        transport: (any ServiceTransport)?,
        lazySession: @escaping @Sendable () -> EvaluateSession,
        allowOnceDirectory: URL?,
        home: HomeDirectory?,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport
        self.eventsTransport = transport?.longPollChannel()
        self.door = GatedEvaluate(lazySession: lazySession)
        self.store = Self.resolveStore(store: nil, allowOnceDirectory: allowOnceDirectory, home: home)
        self.home = home
        self.clock = clock
    }

    public static func missingCore(
        transport: (any ServiceTransport)? = nil,
        allowOnceDirectory: URL? = nil
    ) -> ServiceClient {
        let sandbox = isolatedFactoryDirectory()
        return ServiceClient(
            transport: transport,
            session: .missingCore,
            allowOnceDirectory: allowOnceDirectory ?? sandbox,
            home: HomeDirectory(validating: sandbox.path)
        )
    }

    public static func uncompilableCore(
        transport: (any ServiceTransport)? = nil,
        allowOnceDirectory: URL? = nil
    ) -> ServiceClient {
        let sandbox = isolatedFactoryDirectory()
        return ServiceClient(
            transport: transport,
            session: .uncompilableCore,
            allowOnceDirectory: allowOnceDirectory ?? sandbox,
            home: HomeDirectory(validating: sandbox.path)
        )
    }

    /// Diagnostic fallback uses an empty, isolated grant view and cannot spend authority.
    private func diagnosticPeek(command: ShellCommand, cwd: WorkingDirectory?) async -> EvaluationResult {
        // Grants stay isolated: a diagnostic fallback must neither honor
        // nor consume an existing grant. The allowlist loads from the
        // client's own store directory so saved rules still apply.
        let diagnosticDirectory = Self.isolatedFactoryDirectory()
        defer { try? FileManager.default.removeItem(at: diagnosticDirectory) }
        let diagnosticStore = AllowOnceStore(baseDirectory: diagnosticDirectory)
        let allowlistDirectory = store.baseDirectory
        return await LiveEvaluateWorld(
            home: home,
            store: diagnosticStore,
            gated: door,
            clock: clock,
            allowlist: { cwd, now in
                AllowlistStore(baseDirectory: allowlistDirectory)
                    .loadUserSnapshot(workspacePath: cwd.map(\.rawValue), now: now)
            }
        ).peek(command: command, cwd: cwd)
    }

    /// Diagnostic evaluation: an inProcess result is never execution authorization.
    public func evaluate(command: ShellCommand, cwd: WorkingDirectory? = nil) async -> RoutedEvaluation {
        func inProcessRoute() async -> RoutedEvaluation {
            RoutedEvaluation(result: await diagnosticPeek(command: command, cwd: cwd), path: .inProcess)
        }
        guard let transport else {
            return await inProcessRoute()
        }
        do {
            let reply = try await send(
                EvaluateCall(
                    params: EvaluateParams(
                        request: GatedEvaluate.makeRequest(command: command, home: home),
                        cwd: cwd,
                        clientSemver: ProtocolVersion.serviceSemver
                    )
                ),
                using: transport,
                timeoutMs: transport.oneShotEvaluateTimeoutMs
            )
            switch EvaluationRoute.path(for: .reply(
                clientSemver: ProtocolVersion.serviceSemver,
                advertisedServiceSemver: reply.serviceSemver
            )) {
            case .service:
                return RoutedEvaluation(result: reply.result, path: .service)
            case .inProcess:
                transport.invalidate()
                return await inProcessRoute()
            }
        } catch is IPCCallError {
            transport.invalidate()
            return await inProcessRoute()
        } catch {
            return await inProcessRoute()
        }
    }

    /// Diagnostic convenience only; product execution paths use authenticated hookEvaluate.
    public func evaluateResult(command: ShellCommand, cwd: WorkingDirectory? = nil) async -> EvaluationResult {
        await evaluate(command: command, cwd: cwd).result
    }

    enum IPCCallError: Error, Sendable, Equatable {
        case identityMismatch
        case unexpectedResult
        case service(IPCError)
    }

    /// `undecodableIsServiceError`: an rvd that cannot decode the request
    /// (one that predates its method) answers `decodeFailed`, or
    /// `handshakeRequired` before a hello, under a fresh id, since it never
    /// read the request's. With this set those answers throw `.service`
    /// instead of `.identityMismatch`, so the caller can act on them.
    ///
    /// rvd's Unix socket runs nothing before a hello unless the request
    /// carries its own version. It then answers this request with
    /// `handshakeRequired`, so `send` says hello and asks once more. XPC says
    /// hello by itself and never gets that answer. A hook's request carries
    /// its version and is never sent twice.
    func send<C: IPCCall>(
        _ call: C,
        using transport: any ServiceTransport,
        timeoutMs: Int? = nil,
        hookConsult: Bool = false,
        undecodableIsServiceError: Bool = false
    ) async throws -> C.Reply {
        let request = IPCRequest(method: call.method)
        let body = try IPCJSON.encode(request)
        func ask() async throws -> IPCResponse {
            let data: Data
            if hookConsult {
                data = try await transport.sendHookConsult(
                    body, timeoutMs: timeoutMs ?? transport.oneShotEvaluateTimeoutMs)
            } else if let timeoutMs {
                data = try await transport.send(body, timeoutMs: timeoutMs)
            } else {
                data = try await transport.send(body)
            }
            return try IPCJSON.decode(IPCResponse.self, from: data)
        }
        var response = try await ask()
        if undecodableIsServiceError == false, response.id == request.id,
           case .error(.protocolSkew(.handshakeRequired)) = response.result, request.method.isHookEvaluate == false
        {
            let version = ProtocolVersion.serviceSemver
            let ack = hookConsult
                ? try await transport.helloHookConsult(clientSemver: version)
                : try await transport.hello(clientSemver: version)
            guard skewReason(ack) == nil else {
                transport.invalidate()
                throw IPCCallError.service(.protocolSkew(.handshakeRequired))
            }
            response = try await ask()
        }
        if undecodableIsServiceError, response.protocolName == request.protocolName,
           case .error(let error) = response.result,
           error == .decodeFailed || error == .protocolSkew(.handshakeRequired)
        {
            throw IPCCallError.service(error)
        }
        guard response.id == request.id, response.protocolName == request.protocolName else {
            throw IPCCallError.identityMismatch
        }
        if case .error(let error) = response.result {
            throw IPCCallError.service(error)
        }
        guard let reply = C.extract(response.result) else {
            throw IPCCallError.unexpectedResult
        }
        return reply
    }

    public enum ServiceCommandError: Error, Sendable, Equatable {
        case noTransport
        case service(String)
        case transport(String)
    }

    @available(*, deprecated, renamed: "ServiceCommandError")
    public typealias OperatorCommandError = ServiceCommandError

    /// Untrusted launch proposal. Returns the correlation-only operation ID;
    /// authority arrives only via the host bridge and operator review.
    public func proposeLaunch(_ params: ProposeLaunchParams) async -> Result<
        ProposeLaunchReply, ServiceCommandError
    > {
        guard let transport else {
            return .failure(.noTransport)
        }
        do {
            let reply = try await send(
                ProposeLaunchCall(params: params), using: transport)
            return .success(reply)
        } catch let error as IPCCallError {
            return .failure(mapCallError(error))
        } catch {
            return .failure(.transport(String(describing: error)))
        }
    }

    public func proposalStatus(operationID: UUID) async -> Result<
        ProposalStatusReply, ServiceCommandError
    > {
        guard let transport else {
            return .failure(.noTransport)
        }
        do {
            let reply = try await send(
                ProposalStatusCall(params: ProposalStatusParams(operationID: operationID)),
                using: transport)
            return .success(reply)
        } catch let error as IPCCallError {
            return .failure(mapCallError(error))
        } catch {
            return .failure(.transport(String(describing: error)))
        }
    }

    /// Step 8B.1 TTY attestation: plants the reviewed grant in daemon memory.
    /// Only the pinned genuine CLI passes the daemon's `.cli` role check;
    /// every other caller fails closed there. No transport (or a refused
    /// attestation) means NO grant: the caller must fail closed, never
    /// fall back to file state.
    public func attestTTYRedemption(_ params: AttestTTYRedemptionParams) async -> Result<
        AttestTTYRedemptionReply, ServiceCommandError
    > {
        guard let transport else {
            return .failure(.noTransport)
        }
        do {
            let reply = try await send(
                AttestTTYRedemptionCall(params: params),
                using: transport,
                // rvd holds the reply until the owner answers its prompt.
                timeoutMs: Self.confirmOwnerActionTimeoutMs,
                hookConsult: true
            )
            return .success(reply)
        } catch let error as IPCCallError {
            return .failure(mapCallError(error))
        } catch {
            return .failure(.transport(String(describing: error)))
        }
    }

    /// `rv allow-once mint`: asks rvd to pre-arm a code after its owner check.
    public func mintAllowOnce(_ params: MintAllowOnceParams) async -> Result<
        MintAllowOnceReply, ServiceCommandError
    > {
        guard let transport else {
            return .failure(.noTransport)
        }
        do {
            let reply = try await send(
                MintAllowOnceCall(params: params),
                using: transport,
                // rvd holds the reply until the owner answers its prompt.
                timeoutMs: Self.confirmOwnerActionTimeoutMs,
                hookConsult: true
            )
            return .success(reply)
        } catch let error as IPCCallError {
            return .failure(mapCallError(error))
        } catch {
            return .failure(.transport(String(describing: error)))
        }
    }

    /// Asks rvd to confirm the device owner approves `params.summary`.
    ///
    /// Owner calls (this, `mintAllowOnce`, `attestTTYRedemption`) verify
    /// rvd over the hook-consult session, as hooks do: the peer-trust
    /// manifest when one is installed (a tampered one fails closed),
    /// otherwise the pinned sibling `rvd`. The manifest-only session would
    /// refuse every manifest-free install before the owner saw a prompt.
    public func confirmOwnerAction(_ params: ConfirmOwnerActionParams) async -> Result<
        ConfirmOwnerActionReply, ServiceCommandError
    > {
        guard let transport else {
            return .failure(.noTransport)
        }
        do {
            let reply = try await send(
                ConfirmOwnerActionCall(params: params),
                using: transport,
                timeoutMs: Self.confirmOwnerActionTimeoutMs,
                hookConsult: true
            )
            return .success(reply)
        } catch let error as IPCCallError {
            return .failure(mapCallError(error))
        } catch {
            return .failure(.transport(String(describing: error)))
        }
    }

    func mapCallError(_ error: IPCCallError) -> ServiceCommandError {
        switch error {
        case .identityMismatch:
            return .transport("identityMismatch")
        case .unexpectedResult:
            return .transport("unexpectedResult")
        case .service(let ipcError):
            return .service(String(describing: ipcError))
        }
    }

    /// Whole hook consult budget: two Hello exchanges (3000 ms each, covers
    /// a launchd cold spawn) plus hookEvaluate (8000 ms; rvd enforces its
    /// own shorter deadline). Mirrors the C client's per-exchange budgets.
    static let hookEvaluateTimeoutMs = 14_000
    /// Under `rv observe on` a call rvd cannot answer runs anyway, so the
    /// hook waits less (the C client: 1000 ms hellos, 2500 ms evaluate).
    static let observeAllTimeoutMs = 4_500
    /// macOS: a person answers rvd's Touch ID prompt, which rvd closes after
    /// `OwnerPresence.defaultPromptTimeout` (60 s); this waits past that so
    /// rvd's answer arrives first. Linux: a wrong password costs pam_unix's
    /// ~2 s failure delay.
    static let confirmOwnerActionTimeoutMs = 75_000

    /// `hookEvaluate` with the daemon-miss posture read from `RV_HOOK_WHEN_DOWN`
    /// and the owner's observe choice from their config file. rv doctor's
    /// proof call keeps guarding with rvd down (it proves the hook stops),
    /// as under `rv observe on`: the default `.allow` becomes `.deny` for it.
    public func hookEvaluate(host: HookHost, stdin: String) async -> HookWire {
        let proof = HookProofWire.marker(in: stdin) != nil
        let whenDown = HookWhenDown(environmentValue: CLIProcess.environment()[HookWhenDown.environmentKey])
        return await hookEvaluate(
            host: host,
            stdin: stdin,
            whenDown: whenDown == .allow && proof ? .deny : whenDown,
            ownerObserves: HookObserveFallback.live,
            rvdStateAllowsObserve: HookObserveFallback.rvdStateAllowsObserve,
            observesAll: HookObserveAll.live() && !proof
        )
    }

    /// Authority-bearing hooks never retry through the local evaluation door,
    /// and the request is never resent. A daemon miss is classified and
    /// rendered per `whenDown` (`HookDaemonFallback`; `.allow`, the default,
    /// runs the call and notes it); `ownerObserves` is consulted only on an
    /// unreachable daemon under the opt-in `.ask`; then
    /// `rvdStateAllowsObserve` (live: the rvd state marker) decides between
    /// stepping aside and `.stopped`. Its test default (`true`) keeps the
    /// pre-marker behaviour; production always passes the live reader.
    /// A missing transport (Linux: XDG_RUNTIME_DIR set but empty or too long)
    /// never reached rvd, so it is `.connection`, not `.unreachable`.
    public func hookEvaluate(
        host: HookHost,
        stdin: String,
        whenDown: HookWhenDown,
        ownerObserves: @Sendable (HookHost) -> Bool = { _ in false },
        rvdStateAllowsObserve: @Sendable () -> Bool = { true },
        observesAll: Bool = false
    ) async -> HookWire {
        let started = ContinuousClock.now
        let missNotes = self.missNotes
        func note(_ reason: String) {
            let waited = started.duration(to: .now).components
            missNotes?(HookMissNote(
                at: Int64(Date().timeIntervalSince1970), agent: host.rawValue, reason: reason,
                waitedMs: waited.seconds * 1000 + waited.attoseconds / 1_000_000_000_000_000))
        }
        // `rv observe on` (`HookObserveAll`): nothing stops, every miss is noted.
        func delivered(_ wire: HookWire) -> HookWire {
            guard observesAll, HookObserveAll.stops(wire) else { return wire }
            note(HookMissNote.observeRan)
            return HookObserveAll.allow(host: host, rvdAnswered: true)
        }
        func unavailable(_ failure: HookDaemonFailure) -> HookWire {
            if observesAll {
                note(HookDaemonFallback.rule(for: failure))
                return HookObserveAll.allow(host: host, rvdAnswered: false)
            }
            // Only an absent daemon, and only under the opt-in ask: the
            // default already runs an absent daemon's call (a slow or
            // dropped one stops), and an explicit deny wins.
            guard whenDown == .ask, failure == .unreachable, ownerObserves(host) else {
                return noted(failure, observes: false)
            }
            // ... and only when rvd never ran here or announced its restart:
            // a stopped or crashed rvd keeps the ask/deny fallback.
            guard rvdStateAllowsObserve() else {
                return noted(.stopped, observes: false)
            }
            return noted(failure, observes: true)
        }
        // The note is written before the wire and never changes it.
        func noted(_ failure: HookDaemonFailure, observes: Bool) -> HookWire {
            if let missNotes,
               HookDaemonFallback.notesMiss(host: host, failure: failure, mode: whenDown, ownerObserves: observes) {
                let waited = started.duration(to: .now).components
                missNotes(HookDaemonFallback.missNote(
                    host: host, failure: failure, at: Int64(Date().timeIntervalSince1970),
                    waitedMs: waited.seconds * 1000 + waited.attoseconds / 1_000_000_000_000_000))
            }
            return HookDaemonFallback.wire(
                host: host, failure: failure, mode: whenDown, ownerObserves: observes, owner: stopOwner)
        }
        // No transport proves nothing about rvd: `.connection`, a stop.
        guard let transport else {
            return unavailable(.connection)
        }
        do {
            let reply = try await send(
                HookEvaluateCall(
                    params: HookEvaluateParams(
                        host: host,
                        stdin: stdin,
                        clientSemver: ProtocolVersion.serviceSemver
                    )
                ),
                using: transport,
                timeoutMs: observesAll ? Self.observeAllTimeoutMs : Self.hookEvaluateTimeoutMs,
                hookConsult: true
            )
            switch EvaluationRoute.path(for: .reply(
                clientSemver: ProtocolVersion.serviceSemver,
                advertisedServiceSemver: reply.serviceSemver
            )) {
            case .service:
                return delivered(HookWire(stdout: reply.stdout, exitCode: reply.exitCode, stderr: reply.stderr))
            case .inProcess:
                transport.invalidate()
                return unavailable(.protocol)
            }
        } catch is IPCCallError {
            transport.invalidate()
            return unavailable(.protocol)
        } catch is DecodingError, is EncodingError {
            // No trustworthy verdict: deny and drop the connection, like every
            // other protocol failure. Never `.connection` (a native ask).
            transport.invalidate()
            return unavailable(.protocol)
        } catch {
            return unavailable(HookDaemonFallback.classify(error))
        }
    }

    /// One of rv doctor's timed speed checks: Claude Code's hook call for
    /// `HookProbe.command`, over the consult session hooks use, marked
    /// `HookProbe.doctor` so rvd logs it as rv's own. True when rvd
    /// answered with a reply at all within `timeoutMs` (the verdict does not
    /// matter: this times rvd, it decides nothing).
    func speedProbe(timeoutMs: Int) async -> Bool {
        guard let transport else { return false }
        do {
            _ = try await send(
                HookEvaluateCall(params: HookEvaluateParams(
                    host: .claude, stdin: HookProbe.claudeStdin,
                    clientSemver: ProtocolVersion.serviceSemver, probe: .doctor)),
                using: transport, timeoutMs: timeoutMs, hookConsult: true)
            return true
        } catch {
            return false
        }
    }

    /// How long a person-facing probe waits for rvd's hello and reply.
    static let probeConnectTimeoutMs = 1_000
    static let probeRequestTimeoutMs = 2_000

    /// Client for `rv doctor` / `rv service status`: hook-consult probes pin
    /// the `rvd` beside the hook `rv` (`~/.local/bin/rvd`), exactly as hooks
    /// do, regardless of where this `rv-cli` runs from. A person is
    /// waiting, not an agent's command, so it gives rvd a second to answer:
    /// with the hook budget (200 ms) a busy rvd read as "not running" on
    /// Chris's Mac while it was up (2026-12-11).
    static func probing(home: HomeDirectory?) -> ServiceClient {
#if canImport(XPC)
        let hookRvd = home.map { OwnedPaths(home: $0).localRvd }
        return ServiceClient(
            transport: XPCServiceTransport(
                connectTimeoutMs: probeConnectTimeoutMs, requestTimeoutMs: probeRequestTimeoutMs,
                hookSiblingDaemonPath: hookRvd),
            home: home)
#else
        return ServiceClient(home: home)
#endif
    }

    /// Hook-door liveness over the same consult transport hooks use: a
    /// read-only snapshot, never an evaluation. Retried so a freshly
    /// bootstrapped daemon still starting does not read as down.
    func verifyHookService(attempts: Int = 3, retryDelayNanoseconds: UInt64 = 1_000_000_000) async -> Bool {
        guard let transport else { return false }
        let tries = max(1, attempts)
        for attempt in 0..<tries {
            do {
                try await hookConsultSnapshot(using: transport)
                return true
            } catch {
                if attempt + 1 < tries, retryDelayNanoseconds > 0 {
                    try? await Task.sleep(nanoseconds: retryDelayNanoseconds)
                }
            }
        }
        return false
    }

    /// One hook-door liveness probe, with a miss classified exactly as a
    /// hook classifies it (`HookDaemonFallback.classify`). nil: rvd
    /// answered. Only `.unreachable` means rvd is positively absent.
    func probeHookService() async -> HookDaemonFailure? {
        guard let transport else { return .connection }
        do {
            try await hookConsultSnapshot(using: transport)
            return nil
        } catch is IPCCallError {
            return .protocol
        } catch {
            return HookDaemonFallback.classify(error)
        }
    }

    /// One read-only snapshot over the hook-consult session. rvd's Unix
    /// socket serves nothing but a hello on a fresh connection (any other
    /// first frame answers `handshake required`), so on Linux the probe says
    /// hello first, exactly as `route()` does; without it setup's readiness
    /// wait and the daemon-down owner check read a running rvd as silent.
    /// A skewed hello is a protocol failure: hooks would not trust that rvd.
    private func hookConsultSnapshot(using transport: any ServiceTransport) async throws {
#if !canImport(XPC)
        let ack = try await transport.helloHookConsult(clientSemver: ProtocolVersion.serviceSemver)
        if skewReason(ack) != nil {
            transport.invalidate()
            throw IPCCallError.unexpectedResult
        }
#endif
        _ = try await send(
            DoctorSnapshotCall(),
            using: transport,
            timeoutMs: transport.oneShotEvaluateTimeoutMs,
            hookConsult: true
        )
    }

    public func status() async -> ServiceStatusReport {
        ServiceHealth.inspect(await diagnostics()).statusReport
    }

    /// Probes rvd over the hook-consult session: the same daemon-identity
    /// rule hooks apply (admin manifest when installed, else the sibling
    /// `rvd` pin), so a healthy manifest-free install reads as running.
    ///
    /// Compiling the packs in this process takes seconds, so it happens only
    /// when rvd has no usable answer. A reachable rvd's own pack check speaks
    /// for the fallback (ready only when it reports ok; a missing check is not ready): the same pack
    /// files, and a version-skewed rvd never reaches this arm. `checkingLocalPacks: false` skips the compile on
    /// every arm (bare `rv`, which never shows the fallback) and reports
    /// the fallback as not ready.
    func diagnostics(checkingLocalPacks: Bool = true) async -> ServiceDiagnosticResult {
        let route = await route()
        var snapshotFailure: (any Error)?
        if case .xpc(let transport, _) = route {
            do {
                let snapshot = try await send(DoctorSnapshotCall(), using: transport, hookConsult: true)
                return .xpc(
                    snapshot: snapshot,
                    localCorePacksReady: snapshot.checks.first { $0.id == .packs }?.status == .ok
                )
            } catch {
                snapshotFailure = error
            }
        }
        let localCorePacksReady = checkingLocalPacks && door.corePacksReady
        switch route {
        case .xpc(_, let serviceSemver):
            return localDiagnostic(
                cause: Self.snapshotFailureCause(snapshotFailure),
                corePacksReady: localCorePacksReady,
                serviceSemver: serviceSemver
            )
        case .down:
            return localDiagnostic(cause: .down, corePacksReady: localCorePacksReady)
        case .skew(let reason, let serviceSemver):
            return localDiagnostic(
                cause: .skew(reason),
                corePacksReady: localCorePacksReady,
                serviceSemver: serviceSemver
            )
        case .failed(let failure):
            return localDiagnostic(
                cause: .requestFailed(failure),
                corePacksReady: localCorePacksReady
            )
        }
    }

    /// Why a reachable rvd's doctor snapshot failed.
    private static func snapshotFailureCause(_ error: (any Error)?) -> ServiceFallbackCause {
        switch error {
        case IPCCallError.identityMismatch?:
            .requestFailed(.invalidResponse)
        case IPCCallError.unexpectedResult?:
            .requestFailed(.unexpectedResponse)
        case IPCCallError.service(.protocolSkew(_))?:
            .skew(.protocolMismatch)
        case IPCCallError.service(let service)?:
            .requestFailed(.service(service))
        case let error?:
            .requestFailed(diagnosticFailure(from: error))
        case nil:
            .requestFailed(.unexpectedResponse)
        }
    }

    /// rvd's own typed-policy load for `cwd` (`rv policy status`), over the
    /// hook-consult session and daemon-identity rule hooks use.
    /// `timeout` bounds this one call (capped at `policyStatusTimeoutMs`),
    /// so a `--wait` deadline is not overshot by a slow answer.
    func policyStatus(cwd: WorkingDirectory?, timeout: Duration) async -> PolicyStatusObservation {
        switch await route() {
        case .xpc(let transport, _):
            do {
                let reply = try await send(
                    PolicyStatusCall(params: PolicyStatusParams(cwd: cwd)),
                    using: transport,
                    timeoutMs: Self.policyStatusCallTimeoutMs(timeout),
                    hookConsult: true
                )
                return Self.observation(reply)
            } catch let error as IPCCallError {
                return .unavailable(Self.policyStatusFailure(error))
            } catch {
                // A reply that does not decode is malformed; anything else is transport.
                let failure = Self.diagnosticFailure(from: error)
                return .unavailable(failure == .invalidResponse ? Self.policyStatusRestartHint : failure.statusMessage)
            }
        case .down:
            return .unavailable("rvd is not running")
        case .skew(let reason, _):
            return .unavailable(reason.statusMessage)
        case .failed(let failure):
            return .unavailable(failure.statusMessage)
        }
    }

    /// A ceiling containment check over a large repo layer can take seconds.
    static let policyStatusTimeoutMs = 5_000

    /// `busy` says nothing about the policy: it is "rvd did not answer",
    /// so status falls back to the CLI's own load (exit 3).
    static func observation(_ reply: PolicyStatusReply) -> PolicyStatusObservation {
        switch reply {
        case .status(let status): .rvd(status)
        case .busy: .unavailable("rvd is busy with other status requests")
        }
    }

    static func policyStatusCallTimeoutMs(_ timeout: Duration) -> Int {
        let ms = timeout.components.seconds * 1_000 + timeout.components.attoseconds / 1_000_000_000_000_000
        return Int(max(1, min(Int64(policyStatusTimeoutMs), ms)))
    }

    /// An rvd from before the route (or one replying in another shape)
    /// cannot answer it; restarting onto the installed binary fixes that.
    static let policyStatusRestartHint = "rvd did not understand the request (restart it: rv service restart)"

    /// Only an unknown method or a malformed reply means rvd predates the
    /// route; every other refusal is reported as itself.
    private static func policyStatusFailure(_ error: IPCCallError) -> String {
        switch error {
        case .unexpectedResult, .service(.unknownMethod), .service(.decodeFailed):
            policyStatusRestartHint
        case .service(.authorizationDenied):
            "rvd refused the request (authorization denied)"
        case .service(.protocolSkew(let reason)):
            "rvd reported protocol skew (\(reason.rawValue))"
        case .identityMismatch:
            "rvd's reply did not match the request"
        case .service:
            "rvd returned an error"
        }
    }

    private func localDiagnostic(
        cause: ServiceFallbackCause,
        corePacksReady: Bool,
        serviceSemver: String? = nil
    ) -> ServiceDiagnosticResult {
        .local(
            ServiceFallbackDiagnostic(
                cause: cause,
                corePacksReady: corePacksReady,
                serviceSemver: serviceSemver
            )
        )
    }

    private static func diagnosticFailure(from error: Error) -> ServiceDiagnosticFailure {
        switch error {
        case is DecodingError, is EncodingError:
            .invalidResponse
        case let error as ServiceTransportError:
            .transport(error)
        default:
            xpcClientFailure(error) == .daemonRejected ? .daemonRejected : .transport(.unexpected)
        }
    }

    /// Typed view of `XPCEvaluateClientError`, which otherwise collapses into
    /// "request failed": no listener is down; a failed identity check is a
    /// daemon the hook client would also refuse.
    private enum XPCClientFailure {
        case down
        case daemonRejected
    }

    private static func xpcClientFailure(_ error: Error) -> XPCClientFailure? {
#if canImport(XPC)
        switch error as? XPCEvaluateClientError {
        case .connectFailed, .connectionLost, .cancelled:
            return .down
        case .authenticationFailed:
            return .daemonRejected
        case .malformedReply, nil:
            return nil
        }
#else
        return nil
#endif
    }

    private enum Route {
        case xpc(any ServiceTransport, serviceSemver: String)
        case down
        case skew(ServiceSkewReason, serviceSemver: String)
        case failed(ServiceDiagnosticFailure)
    }

    private func route() async -> Route {
        guard let transport else { return .down }
        do {
            let ack = try await transport.helloHookConsult(clientSemver: ProtocolVersion.serviceSemver)
            if let reason = skewReason(ack) {
                transport.invalidate()
                return .skew(reason, serviceSemver: ack.serviceSemver)
            }
            return .xpc(transport, serviceSemver: ack.serviceSemver)
        } catch let error as ServiceTransportError {
            switch error {
            case .connectFailed, .timeout, .interrupted:
                return .down
            case .decodeFailed, .unexpected:
                return .failed(.transport(error))
            }
        } catch {
            switch Self.xpcClientFailure(error) {
            case .down:
                return .down
            case .daemonRejected:
                return .failed(.daemonRejected)
            case nil:
                return .failed(.transport(.unexpected))
            }
        }
    }

    private func skewReason(_ ack: HelloAckView) -> ServiceSkewReason? {
        if ack.protocolName != ProtocolVersion.name {
            return .protocolMismatch
        }
        if ProtocolVersion.isMajorSkew(
            clientSemver: ProtocolVersion.serviceSemver,
            serviceSemver: ack.serviceSemver
        ) {
            return .majorVersionMismatch
        }
        switch ack.status {
        case .ok:
            return nil
        case .skew(.corePacksUnavailable):
            return .corePacksUnavailable
        case .skew(.majorVersion):
            return .majorVersionMismatch
        case .skew(.protocolSkew):
            return .rejected
        }
    }

    private static func resolveStore(
        store: AllowOnceStore?,
        allowOnceDirectory: URL?,
        home: HomeDirectory?
    ) -> AllowOnceStore {
        if let store {
            return store
        }
        if let allowOnceDirectory {
            return AllowOnceStore(baseDirectory: allowOnceDirectory)
        }
        if let home {
            return AllowOnceStore.makeLive(home: home)
        }
        return AllowOnceStore(baseDirectory: Self.isolatedFactoryDirectory())
    }

    private static func isolatedFactoryDirectory() -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-client-allow-once-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}

private extension IPCMethod {
    var isHookEvaluate: Bool {
        if case .hookEvaluate = self { true } else { false }
    }
}
