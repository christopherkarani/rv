#if canImport(XPC)
import Foundation
import RVIPC
import RVIsolation
import Synchronization
import RVXPC
// unsafe: libxpc predates Sendable annotations; xpc objects are reference-counted and safe to
// use from any thread, which is all the preconcurrency import assumes.
@unsafe @preconcurrency import XPC

/// Raw libxpc listener on `dev.rv.evaluate`. C and Swift share `rv.ipc` xpc_data.
public final class XPCEvaluateListener: Sendable {
    private let runtime: ServiceRuntime
    private let watchdog: IdleWatchdog
    private let serviceName: String
    private let listener = Mutex<xpc_connection_t?>(nil)
    private let actionListener = Mutex<xpc_connection_t?>(nil)
    private let hostRegistry: LiveWorkspaceHostRegistry
    private let uiSessions: LiveOperatorUISessionRegistry
    /// K2 unlock reviews: one per rvd, shared by every UI connection.
    private let unlockCeremonies: UnlockReviewCeremonyService
    /// F2 proposal reviews, likewise.
    private let proposalCeremonies: ProposalReviewCeremonyService

    public convenience init(
        runtime: ServiceRuntime,
        watchdog: IdleWatchdog,
        machServiceName: String = RVService.machServiceName
    ) {
        self.init(
            runtime: runtime,
            watchdog: watchdog,
            machServiceName: machServiceName,
            hostRegistry: LiveWorkspaceHostRegistry(),
            uiSessions: LiveOperatorUISessionRegistry())
    }

    init(
        runtime: ServiceRuntime,
        watchdog: IdleWatchdog,
        machServiceName: String = RVService.machServiceName,
        hostRegistry: LiveWorkspaceHostRegistry,
        uiSessions: LiveOperatorUISessionRegistry
    ) {
        self.runtime = runtime
        self.watchdog = watchdog
        self.serviceName = machServiceName
        self.hostRegistry = hostRegistry
        self.uiSessions = uiSessions
        self.unlockCeremonies = UnlockReviewCeremonyService(
            allowOnce: runtime.allowOnce, grants: runtime.grants,
            recorder: .live(home: runtime.configHome), presence: .live(runtime.ownerPresence))
        self.proposalCeremonies = ProposalReviewCeremonyService(
            proposals: runtime.proposals, recorder: .live(home: runtime.configHome),
            presence: .live(runtime.ownerPresence))
    }

    public func start() {
        // Anonymous endpoint connections cannot rediscover a replacement daemon.
        let actions = xpc_connection_create(nil, nil)
        xpc_connection_set_event_handler(actions) { [weak self] event in
            // unsafe: xpc_* calls get String keys as C strings that live for the call; xpc_get_type returns
            // an opaque type tag only compared for identity; xpc objects are retained by Swift for as long as
            // they are used.
            if unsafe xpc_get_type(event) == XPC_TYPE_CONNECTION {
                self?.accept(event, discoveryOnly: false)
            }
        }
        actionListener.withLock { $0 = actions }
        xpc_connection_resume(actions)
        let connection = unsafe xpc_connection_create_mach_service(
            serviceName,
            nil,
            UInt64(XPC_CONNECTION_MACH_SERVICE_LISTENER)
        )
        xpc_connection_set_event_handler(connection) { [weak self] event in
            self?.handleListenerEvent(event)
        }
        listener.withLock { $0 = connection }
        xpc_connection_resume(connection)
    }

    public func stop() {
        let actions = actionListener.withLock { state -> xpc_connection_t? in
            let current = state
            state = nil
            return current
        }
        if let actions { xpc_connection_cancel(actions) }
        let existing = listener.withLock { listener -> xpc_connection_t? in
            let current = listener
            listener = nil
            return current
        }
        if let existing {
            xpc_connection_cancel(existing)
        }
    }

    private func handleListenerEvent(_ event: xpc_object_t) {
        // unsafe: xpc_* calls get String keys as C strings that live for the call; xpc_get_type returns an
        // opaque type tag only compared for identity; xpc objects are retained by Swift for as long as they
        // are used.
        let type = unsafe xpc_get_type(event)
        if unsafe type == XPC_TYPE_ERROR {
            return
        }
        if unsafe type == XPC_TYPE_CONNECTION {
            accept(event, discoveryOnly: true)
        }
    }

    private func accept(_ peer: xpc_connection_t, discoveryOnly: Bool) {
        let endpoint = discoveryOnly ? actionListener.withLock { listener in
            listener.map { XPCHeld(xpc_endpoint_create($0)) }
        } : nil
        let session = XPCPeerSession(runtime: runtime, watchdog: watchdog,
            discoveryOnly: discoveryOnly, actionEndpoint: endpoint, hostRegistry: hostRegistry,
            uiSessions: uiSessions, unlockCeremonies: unlockCeremonies, proposalCeremonies: proposalCeremonies)
        xpc_connection_set_event_handler(peer) { event in
            session.handle(event)
        }
        xpc_connection_resume(peer)
    }
}

final class XPCPeerSession: Sendable {
    private let runtime: ServiceRuntime
    private let watchdog: IdleWatchdog
    private let handshake = Mutex(false)
    private let discoveryOnly: Bool
    private let actionEndpoint: XPCHeld?
    private let connectionID = UUID()
    private let hostRegistry: LiveWorkspaceHostRegistry
    private let uiSessions: LiveOperatorUISessionRegistry
    private let ceremonies: WorkspaceOperatorCeremonyService
    private let actionCeremonies: ActionApprovalCeremonyService
    private let hookCeremonies: HookReviewCeremonyService
    private let unlockCeremonies: UnlockReviewCeremonyService?
    private let proposalCeremonies: ProposalReviewCeremonyService?
    private let hostLiveness = HostBridgeLiveness()
    private let beginTransaction: @Sendable () -> Void
    private let endTransaction: @Sendable () -> Void

    init(
        runtime: ServiceRuntime,
        watchdog: IdleWatchdog,
        discoveryOnly: Bool = false,
        actionEndpoint: XPCHeld? = nil,
        hostRegistry: LiveWorkspaceHostRegistry = LiveWorkspaceHostRegistry(),
        uiSessions: LiveOperatorUISessionRegistry = LiveOperatorUISessionRegistry(),
        ceremonies: WorkspaceOperatorCeremonyService? = nil,
        actionCeremonies: ActionApprovalCeremonyService? = nil,
        hookCeremonies: HookReviewCeremonyService? = nil,
        unlockCeremonies: UnlockReviewCeremonyService? = nil,
        proposalCeremonies: ProposalReviewCeremonyService? = nil,
        beginTransaction: @escaping @Sendable () -> Void = { xpc_transaction_begin() },
        endTransaction: @escaping @Sendable () -> Void = { xpc_transaction_end() }
    ) {
        self.runtime = runtime
        self.watchdog = watchdog
        self.discoveryOnly = discoveryOnly
        self.actionEndpoint = actionEndpoint
        self.hostRegistry = hostRegistry
        self.uiSessions = uiSessions
        self.ceremonies = ceremonies ?? runtime.ceremonies
        self.actionCeremonies = actionCeremonies ?? runtime.actionCeremonies
        self.hookCeremonies = hookCeremonies ?? runtime.hookCeremonies
        self.unlockCeremonies = unlockCeremonies
        self.proposalCeremonies = proposalCeremonies
        self.beginTransaction = beginTransaction
        self.endTransaction = endTransaction
    }

    @discardableResult
    func handle(_ event: xpc_object_t) -> Task<Void, Never>? {
        // unsafe: xpc_* calls get String keys as C strings that live for the call; xpc_get_type returns an
        // opaque type tag only compared for identity; xpc objects are retained by Swift for as long as they
        // are used.
        let type = unsafe xpc_get_type(event)
        if unsafe type == XPC_TYPE_ERROR {
            hostLiveness.disconnect()
            let registry = hostRegistry
            let sessions = uiSessions
            let ceremonies = ceremonies
            let actionCeremonies = actionCeremonies
            let hookCeremonies = hookCeremonies
            let unlockCeremonies = unlockCeremonies
            let proposalCeremonies = proposalCeremonies
            let id = connectionID
            return Task {
                await registry.disconnect(connectionID: id)
                await ceremonies.hostConnectionLost(connectionID: id)
                await actionCeremonies.hostConnectionLost(connectionID: id)
                if let uiConnection = await sessions.disconnect(connectionID: id) {
                    await ceremonies.uiConnectionLost(uiConnection)
                    await actionCeremonies.uiConnectionLost(uiConnection)
                    await hookCeremonies.uiConnectionLost(uiConnection)
                    await unlockCeremonies?.uiConnectionLost(uiConnection)
                    await proposalCeremonies?.uiConnectionLost(uiConnection)
                }
            }
        }
        guard unsafe type == XPC_TYPE_DICTIONARY else {
            return nil
        }
        // Admission is synchronous and shares the idle-exit lock: once rvd
        // decided to exit (idle or replaced binary), the message is dropped
        // and the client reconnects to the relaunched daemon.
        let receivedAt = ContinuousClock.now
        guard watchdog.beginRequest() else {
            return nil
        }
        // The message's audit-token-backed SecCode is captured synchronously.
        // A payload PID, host label or later connection lookup cannot replace it.
        let trust = (try? ProtectedPeerTrustConfiguration.installed()) ?? .denyAll
        let context: AuthenticatedRequestContext
        if let peer = try? MacOSPeerAuthenticator.capture(
            message: event, connectionID: connectionID, trust: trust
        ) {
            context = .captured(peer: peer, connectionID: connectionID)
        } else {
            context = .unauthenticated
        }
        beginTransaction()
        let held = XPCHeld(event)
        // On the message's own lane: a busy cooperative pool must not hold
        // a hook's reply past its deadline (`HookLane`).
        return Task(executorPreference: HookLane("rv.xpc.serve")) {
            defer {
                self.endTransaction()
                self.watchdog.endRequest()
            }
            let message = held.object
            let incoming = XPCIPCWire.body(from: message)
            let stdinOverlay = XPCIPCWire.stdin(from: message)
            let accepted = self.handshake.withLock { $0 }
            if XPCWorkspaceHostBridge.handles(message) {
                await XPCWorkspaceHostBridge.handle(message: held, context: context,
                    handshakeOK: accepted, discoveryOnly: self.discoveryOnly,
                    liveness: self.hostLiveness, registry: self.hostRegistry, runtime: self.runtime)
                return
            }
            if XPCActionApprovalBridge.handles(message) {
                await XPCActionApprovalBridge.handle(message: held, context: context,
                    handshakeOK: accepted, discoveryOnly: self.discoveryOnly,
                    liveness: self.hostLiveness, ceremonies: self.actionCeremonies)
                return
            }
            if XPCOperatorUIBridge.handles(message) {
                await XPCOperatorUIBridge.handle(message: held, context: context,
                    handshakeOK: accepted, discoveryOnly: self.discoveryOnly,
                    sessions: self.uiSessions, ceremonies: self.ceremonies,
                    actionCeremonies: self.actionCeremonies,
                    hookCeremonies: self.hookCeremonies,
                    unlockCeremonies: self.unlockCeremonies,
                    proposalCeremonies: self.proposalCeremonies)
                return
            }
            let incomingReply: IncomingReply
            let isHello = incoming.flatMap { try? IPCJSON.decode(Hello.self, from: $0) } != nil
            if self.discoveryOnly && !isHello {
                let request = incoming.flatMap { try? IPCJSON.decode(IPCRequest.self, from: $0) }
                let response = IPCResponse(id: request?.id ?? UUID(), result: .error(.authorizationDenied))
                incomingReply = IncomingReply(frame: (try? IPCJSON.encode(response)) ?? Data(), handshakeAccepted: false)
            } else if let incoming, let hello = self.runtime.helloReply(incoming) {
                // Off the actor: a Hello never waits behind evaluations.
                incomingReply = hello
            } else if let incoming {
                incomingReply = await self.runtime.handleIncoming(
                    incoming,
                    handshakeOK: accepted,
                    stdinOverlay: stdinOverlay,
                    context: context,
                    receivedAt: receivedAt
                )
            } else {
                let response = IPCResponse(id: UUID(), result: .error(.decodeFailed))
                incomingReply = IncomingReply(
                    frame: (try? IPCJSON.encode(response)) ?? Data(),
                    handshakeAccepted: accepted
                )
            }
            self.handshake.withLock { $0 = incomingReply.handshakeAccepted }
            guard let reply = xpc_dictionary_create_reply(message) else {
                return
            }
            XPCIPCWire.set(incomingReply.frame, on: reply)
            if isHello && incomingReply.handshakeAccepted, let endpoint = self.actionEndpoint {
                // unsafe: xpc_* calls get String keys as C strings that live for the call; xpc_get_type
                // returns an opaque type tag only compared for identity; xpc objects are retained by Swift
                // for as long as they are used.
                unsafe xpc_dictionary_set_value(reply, XPCIPCWire.actionEndpointKey, endpoint.object)
            }
            if let peer = xpc_dictionary_get_remote_connection(message) {
                xpc_connection_send_message(peer, reply)
            }
        }
    }
}
#endif
