#if canImport(XPC)
import Darwin
import Foundation
import Synchronization
import RVIsolation
import RVIPC
@preconcurrency import XPC
import enum RVDomain.PathText

public final class XPCEvaluateClient: Sendable {
    public let serviceName: String
    private let state: Mutex<ClientState>
    private let daemonTrust: DaemonTrustMode
    private let siblingDaemonPath: String?

    /// How strictly replies must prove daemon identity. Hook consult mirrors
    /// the daemon's own matrix: it confers no authority beyond an allow/deny
    /// for a cooperating host, and one-click installs have no admin trust
    /// manifest, so role-gating would brick them. Every other method keeps
    /// requiring the manifest `.service` role.
    public enum DaemonTrustMode: Sendable {
        case manifestRequired
        case hookConsult
    }

    /// Never cancel/resume a connection while holding the state lock.
    private struct ClientState {
        var connection: xpc_connection_t?
        var opened = 0
        /// Cleared, never reset, once any reply arrives or this client cancels
        /// its discovery connection itself: a client that heard from rvd has
        /// no later failure that proves rvd absent, and our own cancel also
        /// surfaces on pending replies as INVALID.
        var absenceProvable = true
    }

    public init(
        serviceName: String = RVMachService.name,
        daemonTrust: DaemonTrustMode = .manifestRequired,
        siblingDaemonPath: String? = nil
    ) {
        self.serviceName = serviceName
        self.daemonTrust = daemonTrust
        self.siblingDaemonPath = siblingDaemonPath
        self.state = Mutex(ClientState())
    }

    /// `rvd` beside the running executable (install layout), canonicalized.
    static func defaultSiblingDaemonPath() -> String? {
        var capacity = UInt32(PATH_MAX)
        var buffer = [CChar](repeating: 0, count: Int(capacity))
        guard _NSGetExecutablePath(&buffer, &capacity) == 0 else { return nil }
        let executable = String(cString: buffer)
        let directory = PathText.deletingLastComponent(executable)
        guard !directory.isEmpty else { return nil }
        return (directory as NSString).appendingPathComponent("rvd")
    }

    /// Verifies the sender of one reply before any field is consumed.
    private func verifyDaemon(reply: xpc_object_t) -> Bool {
        switch daemonTrust {
        case .manifestRequired:
            guard let trust = try? ProtectedPeerTrustConfiguration.installed(),
                let peer = try? MacOSPeerAuthenticator.capture(
                    message: reply, connectionID: UUID(), trust: trust
                ), peer.componentRole == .service
            else { return false }
            return true
        case .hookConsult:
            switch ProtectedPeerTrustConfiguration.hookTrustSource() {
            case .manifest(let trust):
                guard let peer = try? MacOSPeerAuthenticator.capture(
                    message: reply, connectionID: UUID(), trust: trust
                ), peer.componentRole == .service
                else { return false }
                return true
            case .siblingPin:
                guard let sibling = siblingDaemonPath ?? Self.defaultSiblingDaemonPath(),
                    let peer = try? MacOSPeerAuthenticator.capture(
                        message: reply, connectionID: UUID(), trust: .denyAll
                    ), peer.evidence.effectiveUserID == geteuid()
                else { return false }
                return MacOSPeerCodeVerifier.matchesSibling(
                    peer: peer.evidence.codeIdentity, siblingPath: sibling)
            case .invalid:
                return false
            }
        }
    }

    public var openedConnectionCount: Int {
        state.withLock { $0.opened }
    }

    public func invalidate() {
        let existing = state.withLock { state -> xpc_connection_t? in
            let current = state.connection
            state.connection = nil
            if current != nil {
                state.absenceProvable = false
            }
            return current
        }
        if let existing {
            xpc_connection_cancel(existing)
        }
    }

    public func perform(_ body: Data) async throws -> Data {
        if Task.isCancelled {
            throw XPCEvaluateClientError.cancelled
        }
        let discovery = try liveConnection()
        let hello = try IPCJSON.encode(Hello())
        // This reply is authenticated before its endpoint field is inspected.
        let discoveryReply = try await exchange(hello, on: discovery, requireEndpoint: true)
        let discoveryAck = try IPCJSON.decode(HelloAck.self, from: discoveryReply.body)
        guard discoveryAck.status == .ok, let endpoint = discoveryReply.endpoint else {
            invalidate()
            throw XPCEvaluateClientError.authenticationFailed
        }
        let actions = xpc_connection_create_from_endpoint(endpoint.object)
        let heldActions = XPCHeld(actions)
        xpc_connection_set_event_handler(actions) { event in
            if xpc_get_type(event) == XPC_TYPE_ERROR {
                xpc_connection_cancel(heldActions.object)
            }
        }
        xpc_connection_resume(actions)
        defer { xpc_connection_cancel(actions) }
        // Authenticate this exact non-rediscoverable peer before sending action bytes.
        let actionHello = try await exchange(hello, on: actions)
        let actionAck = try IPCJSON.decode(HelloAck.self, from: actionHello.body)
        guard actionAck.status == .ok else {
            throw XPCEvaluateClientError.authenticationFailed
        }
        return (try await exchange(body, on: actions)).body
    }

    private struct VerifiedExchange: Sendable {
        let body: Data
        let endpoint: XPCHeld?
    }

    /// The error a failed reply maps to. Only launchd refusing the discovery
    /// Hello as invalid (not registered), while absence is still provable
    /// (see `ClientState.absenceProvable`), is `.connectFailed`. Any other connection error is
    /// `.connectionLost` (a live rvd went away, or a verified one dropped the
    /// request), mirroring `xpc_exchange` in Sources/rv-c/rv.c.
    static func replyFailure(
        _ error: xpc_object_t, discovery: Bool, absenceProvable: Bool
    ) -> XPCEvaluateClientError {
        discovery && absenceProvable && error === XPC_ERROR_CONNECTION_INVALID
            ? .connectFailed
            : .connectionLost
    }

    /// Whether a discovery connection event retires the cached connection.
    /// Only INVALID does (the connection is already dead, so cancel is a
    /// no-op). INTERRUPTED keeps it: launchd relaunches rvd on the next send,
    /// and cancelling here would turn pending replies into INVALID, which
    /// `replyFailure` would read as "never registered" for an rvd that died
    /// mid-request.
    static func dropsCachedConnection(on event: xpc_object_t) -> Bool {
        event === XPC_ERROR_CONNECTION_INVALID
    }

    /// `requireEndpoint` marks the discovery Hello on the Mach service, the
    /// only exchange whose connection error can mean rvd is absent; see
    /// `replyFailure`.
    private func exchange(_ body: Data, on connection: xpc_connection_t, requireEndpoint: Bool = false) async throws -> VerifiedExchange {
        let once = OnceResume<VerifiedExchange>()
        let held = XPCHeld(connection)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if once.install(continuation) {
                    return
                }
                if Task.isCancelled {
                    once.resume(throwing: XPCEvaluateClientError.cancelled)
                    return
                }
                let message = xpc_dictionary_create_empty()
                XPCIPCWire.set(body, on: message)
                xpc_connection_send_message_with_reply(held.object, message, nil) { reply in
                    let type = xpc_get_type(reply)
                    if type == XPC_TYPE_ERROR {
                        // No cancel: INVALID is already dead, INTERRUPTED must
                        // not poison concurrent replies on the shared discovery
                        // connection, and perform() cancels action connections.
                        let provable = self.state.withLock { $0.absenceProvable }
                        once.resume(throwing: Self.replyFailure(
                            reply, discovery: requireEndpoint, absenceProvable: provable))
                        return
                    }
                    self.state.withLock { $0.absenceProvable = false }
                    // A Mach service name is not server identity. Do not consume
                    // authority-bearing results from an unverified daemon.
                    guard self.verifyDaemon(reply: reply) else {
                        xpc_connection_cancel(held.object)
                        once.resume(throwing: XPCEvaluateClientError.authenticationFailed)
                        self.invalidate()
                        return
                    }
                    guard let data = XPCIPCWire.body(from: reply) else {
                        once.resume(throwing: XPCEvaluateClientError.malformedReply)
                        return
                    }
                    let endpoint: XPCHeld?
                    if requireEndpoint {
                        guard let object = xpc_dictionary_get_value(reply, XPCIPCWire.actionEndpointKey),
                            xpc_get_type(object) == XPC_TYPE_ENDPOINT else {
                            xpc_connection_cancel(held.object)
                            once.resume(throwing: XPCEvaluateClientError.malformedReply)
                            return
                        }
                        endpoint = XPCHeld(object)
                    } else {
                        endpoint = nil
                    }
                    once.resume(returning: VerifiedExchange(body: data, endpoint: endpoint))
                }
            }
        } onCancel: {
            xpc_connection_cancel(held.object)
            once.resume(throwing: XPCEvaluateClientError.cancelled)
            self.invalidate()
        }
    }

    private func liveConnection() throws -> xpc_connection_t {
        if let existing = state.withLock({ $0.connection }) {
            return existing
        }

        let created = xpc_connection_create_mach_service(serviceName, nil, 0)
        let heldCreated = XPCHeld(created)
        xpc_connection_set_event_handler(created) { [weak self] event in
            if Self.dropsCachedConnection(on: event) {
                self?.forget(heldCreated.object)
            }
        }

        let winner = state.withLock { state -> xpc_connection_t in
            if let existing = state.connection {
                return existing
            }
            state.connection = created
            state.opened += 1
            return created
        }
        if winner !== created {
            xpc_connection_cancel(created)
            return winner
        }
        xpc_connection_resume(created)
        return created
    }

    private func forget(_ candidate: xpc_connection_t) {
        xpc_connection_cancel(candidate)
        state.withLock {
            if $0.connection === candidate {
                $0.connection = nil
            }
        }
    }
}

public enum XPCEvaluateClientError: Error, Sendable, Equatable {
    case authenticationFailed
    /// launchd refused the discovery connection (service not registered):
    /// nothing reached rvd.
    case connectFailed
    /// The connection failed after it may have reached rvd: an interrupted
    /// discovery, or any error once the daemon was verified.
    case connectionLost
    /// A verified reply without the expected IPC body or action endpoint.
    case malformedReply
    case cancelled
}
#endif
