#if os(Linux)
import Foundation
import Glibc
import RVDomain
import RVIPC
import RVIsolation

/// rvd's end of the workspace hosts' lines: it files what a box asks for,
/// says how the ask stands, and spends the owner's yes. What
/// `XPCWorkspaceHostBridge` and `XPCActionApprovalBridge` are on macOS.
///
/// Only rv's own workspace host may open a line. Who is at the other end is
/// read from the kernel again for every message, and
/// `ActionApprovalCeremonyService` asks the host about the agent before and
/// after anything it decides.
struct HostLineListener: Sendable {
    /// Lines and unanswered questions at once. A box holds at most 16
    /// requests and polls each once a second.
    static let maximumLines = 64
    static let maximumQuestions = 64

    let hosts: LiveWorkspaceHostRegistry
    let approvals: ActionApprovalCeremonyService
    /// Which programs are rv's. Nil opens no line.
    var programs = LinuxPeerIdentity.installed()
    var agentLimit = DispatchTimeInterval.seconds(5)
    private let lines = UnixConnectionSlots(limit: Self.maximumLines)

    init(
        hosts: LiveWorkspaceHostRegistry, approvals: ActionApprovalCeremonyService,
        programs: LinuxPeerIdentity? = .installed(), agentLimit: DispatchTimeInterval = .seconds(5)
    ) {
        self.hosts = hosts
        self.approvals = approvals
        self.programs = programs
        self.agentLimit = agentLimit
    }

    /// Serves one line until the host hangs up, on the connection's own
    /// thread. The caller closes the socket.
    func serve(_ socket: Int32, opening: HostLineOpening, connection: UUID, watchdog: IdleWatchdog) {
        let line = HostLine(socket: socket, waitsToSend: false)
        guard lines.acquire() else { return refuse(line) }
        defer { lines.release() }
        guard let programs, let host = programs.peer(socket, connectionID: connection),
            host.componentRole == .workspaceHost, Self.waitsForever(socket)
        else { return refuse(line) }
        let caller = Caller(line: line, socket: socket, programs: programs, host: host)
        guard finish({ await register(caller, opening.registration) }) else { return refuse(line) }
        line.send(HostLineMessage(id: 0, body: .opened))
        let questions = UnixConnectionSlots(limit: Self.maximumQuestions)
        line.run { message in
            guard caller.isStillThere, watchdog.beginRequest() else { return line.hangUp() }
            guard questions.acquire() else {
                line.send(HostLineMessage(id: message.id, body: .denied))
                return watchdog.endRequest()
            }
            Task {
                let answer = await answer(message.body, from: host)
                line.send(HostLineMessage(id: message.id, body: answer))
                questions.release()
                watchdog.endRequest()
            }
        }
        // No ask outlives the box that made it.
        _ = finish {
            await hosts.disconnect(connectionID: connection)
            await approvals.hostConnectionLost(connectionID: connection)
            return true
        }
    }

    private func refuse(_ line: HostLine) {
        line.send(HostLineMessage(id: 0, body: .refused))
    }

    /// The host at the other end of one socket.
    private struct Caller: Sendable {
        let line: HostLine
        let socket: Int32
        let programs: LinuxPeerIdentity
        let host: AuthenticatedPeer

        var isStillThere: Bool { programs.evidence(socket) == host.evidence }
    }

    private func register(_ caller: Caller, _ registration: HostBridgeRegistration) async -> Bool {
        let limit = agentLimit
        do {
            try await hosts.register(
                peer: caller.host,
                workspace: WorkspaceSessionID(rawValue: registration.workspace),
                host: WorkspaceHostID(rawValue: registration.host),
                generation: WorkspaceHostGeneration(rawValue: registration.generation),
                isConnected: { caller.line.isOpen },
                validate: { reference in
                    // Only an answer says that an agent has ended. Silence is
                    // a failed check, not an ended agent.
                    guard case .active(let validity)? = await caller.line.ask(.isActive(reference), within: limit),
                        caller.isStillThere
                    else { throw LiveWorkspaceHostError.validityRPCFailed }
                    return validity
                })
            return true
        } catch {
            return false
        }
    }

    private func answer(_ question: HostLineMessage.Body, from host: AuthenticatedPeer) async -> HostLineMessage.Body {
        switch question {
        case .create(let ask):
            guard let created = try? await approvals.requestApproval(ask, hostPeer: host) else { return .denied }
            return .created(created)
        case .status(let ask):
            return .standing(await approvals.approvalStatus(ask, hostPeer: host))
        case .consume(let ask):
            return .decided(await approvals.consumeApproval(ask, hostPeer: host))
        case .cancel(let ask):
            return .standing(await approvals.cancelApproval(ask, hostPeer: host))
        case .opened, .refused, .created, .standing, .decided, .denied, .isActive, .active:
            return .denied
        }
    }

    /// A line is quiet for as long as its box asks for nothing.
    private static func waitsForever(_ socket: Int32) -> Bool {
        var never = timeval()
        // unsafe: `&never` points to a local that outlives the call.
        return unsafe setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &never, socklen_t(MemoryLayout<timeval>.size)) == 0
    }

    /// Waits on this connection's thread for what only an actor can do.
    private func finish(_ work: @escaping @Sendable () async -> Bool) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let result = Locked(false)
        Task {
            result.set(await work())
            done.signal()
        }
        done.wait()
        return result.value
    }
}
#endif
