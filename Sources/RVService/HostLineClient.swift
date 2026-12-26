#if os(Linux)
import Foundation
import Glibc
import RVDomain
import RVIPC
import RVIsolation
import RVIsolationCore
import Synchronization

/// A workspace host's end of its line to rvd, on Linux: where a box's
/// request waits for the owner's yes. What `WorkspaceHostBridgeClient` and
/// `HostActionApprovalBackend` are on macOS.
///
/// The line opens with the first ask and stays open. When rvd restarts, the
/// next ask opens a new one, and what waited before is gone: the new rvd
/// does not know it. Every failure is a no: no rvd, an rvd that is not rv's
/// own, a refused or late answer, an agent that has ended.
public final class HostLineClient: ActionApprovalAsking, Sendable {
    private struct Dial {
        var line: HostLine?
        /// When rvd last could not be reached, so that everyone who waited
        /// for the same attempt shares its answer.
        var failed: ContinuousClock.Instant?

        /// The open line, or what `open` makes.
        mutating func use(orOpen open: () -> HostLine?) -> HostLine? {
            if let line, line.isOpen { return line }
            if let failed, failed.duration(to: .now) < .seconds(1) { return nil }
            line = open()
            failed = line == nil ? .now : nil
            return line
        }
    }

    private let authority = Mutex<WorkspacePrincipalAuthority?>(nil)
    /// Held while the line opens: one opens, and the others wait for it.
    private let dial = Mutex(Dial())
    private let socketPath: @Sendable () -> String?
    private let programs: LinuxPeerIdentity?
    private let limit: DispatchTimeInterval
    private let secondsToOpen: Int

    public convenience init() {
        self.init(socketPath: { (try? UnixSocketPath.production())?.path }, programs: .installed())
    }

    /// `limit` is longer than rvd's own for asking about the agent, which it
    /// may do twice for one question.
    init(
        socketPath: @escaping @Sendable () -> String?, programs: LinuxPeerIdentity?,
        limit: DispatchTimeInterval = .seconds(11), secondsToOpen: Int = 10
    ) {
        self.socketPath = socketPath
        self.programs = programs
        self.limit = limit
        self.secondsToOpen = secondsToOpen
    }

    /// The host whose agents may ask. Before this nobody can.
    public func serve(_ authority: WorkspacePrincipalAuthority) {
        self.authority.withLock { $0 = authority }
    }

    // MARK: Asking

    public func createApproval(
        subject: RuntimeAdmissionSubject, action: ProposedAction, reason: RuntimeAskReason, policyContext: String
    ) -> CreatedActionApproval? {
        guard let agent = subject.agent, let reference = running(subject) else { return nil }
        let ask = HostActionApprovalCreateDTO(
            reference: reference, action: action, reason: reason, policyContext: policyContext,
            definitionID: agent.instance.definitionID, definitionRevision: agent.instance.definitionRevision)
        guard case .created(let created)? = exchange(.create(ask)), isRunning(reference) else { return nil }
        return CreatedActionApproval(
            approvalID: created.approvalID, continuationID: created.continuationID, subject: subject)
    }

    public func approvalStatus(_ approval: CreatedActionApproval) -> HostActionApprovalStatus? {
        guard let reference = running(approval.subject) else { return nil }
        let ask = HostActionApprovalStatusDTO(approvalID: approval.approvalID, reference: reference)
        guard case .standing(let reply)? = exchange(.status(ask)), isRunning(reference) else { return nil }
        return reply.status
    }

    public func consumeApproval(_ approval: CreatedActionApproval, actionDigestHex: String) -> Bool {
        guard let reference = running(approval.subject) else { return false }
        let ask = HostActionApprovalConsumeDTO(
            approvalID: approval.approvalID, reference: reference, actionDigestHex: actionDigestHex,
            continuationID: approval.continuationID)
        guard case .decided(let decision)? = exchange(.consume(ask)), isRunning(reference) else { return false }
        return decision.mayExecute
    }

    /// Also for an agent that has ended: it names what rvd may forget, and
    /// allows nothing.
    public func cancelApproval(_ approval: CreatedActionApproval) {
        guard let authority = authority.withLock({ $0 }),
            let reference = authority.descriptiveReference(for: approval.subject)
        else { return }
        _ = exchange(.cancel(HostActionApprovalCancelDTO(approvalID: approval.approvalID, reference: reference)))
    }

    /// The agent `subject` names, if it runs now. The host's own records say
    /// so, never the caller.
    private func running(_ subject: RuntimeAdmissionSubject) -> AgentPrincipalReference? {
        guard let agent = subject.agent, agent.isUsable,
            let reference = authority.withLock({ $0 })?.reference(forRuntime: subject.session.id),
            reference.agentInstanceID == agent.instance.id,
            reference.workspaceSessionID == subject.session.workspaceSessionID
        else { return nil }
        return reference
    }

    private func isRunning(_ reference: AgentPrincipalReference) -> Bool {
        authority.withLock({ $0 })?.resolve(reference) != nil
    }

    // MARK: The line

    private func exchange(_ question: HostLineMessage.Body) -> HostLineMessage.Body? {
        line()?.waitFor(question, within: limit)
    }

    private func line() -> HostLine? {
        guard let authority = authority.withLock({ $0 }) else { return nil }
        return dial.withLock { $0.use { open(for: authority) } }
    }

    private func open(for authority: WorkspacePrincipalAuthority) -> HostLine? {
        guard let path = socketPath(), let programs, let socket = Self.connect(to: path, seconds: secondsToOpen) else { return nil }
        let registration = HostBridgeRegistration(
            workspace: authority.workspace.rawValue, host: authority.host.rawValue,
            generation: authority.generation.rawValue)
        // Whoever bound the path could be anyone. Only rv's own service is
        // told anything, or believed.
        guard programs.evidence(socket)?.componentRole == .service,
            Self.greet(socket, HostLineOpening(registration: registration)), Self.setReadLimit(socket, seconds: 0)
        else {
            close(socket)
            return nil
        }
        let line = HostLine(socket: socket, waitsToSend: true)
        let thread = Thread {
            line.run { message in
                guard case .isActive(let reference) = message.body else { return line.hangUp() }
                line.send(HostLineMessage(id: message.id, body: .active(authority.resolve(reference))))
            }
            close(socket)
        }
        thread.name = "rv.host-line"
        thread.start()
        return line
    }

    private static func connect(to path: String, seconds: Int) -> Int32? {
        guard let socket = try? UnixFrameIO.openStream() else { return nil }
        guard var address = try? UnixFrameIO.sockaddr(path: path), setReadLimit(socket, seconds: seconds),
            setLimit(socket, SO_SNDTIMEO, seconds: seconds)
        else {
            close(socket)
            return nil
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            // unsafe: sockaddr_un is layout-compatible with sockaddr for connect(2); the rebound pointer is
            // used only inside the closure with the true struct size.
            unsafe pointer.withMemoryRebound(to: Glibc.sockaddr.self, capacity: 1) {
                unsafe Glibc.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            close(socket)
            return nil
        }
        return socket
    }

    /// The hello every client of rvd sends, then the opening.
    private static func greet(_ socket: Int32, _ opening: HostLineOpening) -> Bool {
        do {
            try UnixFrameIO.writeFrame(fd: socket, body: IPCJSON.encode(Hello()))
            let welcome = try IPCJSON.decode(HelloAck.self, from: UnixFrameIO.readFrame(fd: socket))
            guard welcome.status == .ok else { return false }
            try UnixFrameIO.writeFrame(fd: socket, body: IPCJSON.encode(opening))
            let answer = try IPCJSON.decode(HostLineMessage.self, from: UnixFrameIO.readFrame(fd: socket))
            return answer.body == .opened
        } catch {
            return false
        }
    }

    private static func setReadLimit(_ socket: Int32, seconds: Int) -> Bool {
        setLimit(socket, SO_RCVTIMEO, seconds: seconds)
    }

    private static func setLimit(_ socket: Int32, _ option: Int32, seconds: Int) -> Bool {
        var limit = timeval(tv_sec: seconds, tv_usec: 0)
        // unsafe: `&limit` points to a local that outlives the call.
        return unsafe setsockopt(socket, SOL_SOCKET, option, &limit, socklen_t(MemoryLayout<timeval>.size)) == 0
    }
}

extension WorkspacePrincipalAuthority {
    /// Names `subject`'s agent whether it runs or has ended, from this
    /// host's own records. For a cancel only: rvd looks up whether the agent
    /// is live before it does anything.
    func descriptiveReference(for subject: RuntimeAdmissionSubject) -> AgentPrincipalReference? {
        guard let agent = subject.agent, agent.isUsable,
            let record = descriptiveInstanceForCancel(forRuntime: subject.session.id),
            record.id == agent.instance.id, record.runtimeSessionID == subject.session.id,
            record.workspaceSessionID == subject.session.workspaceSessionID
        else { return nil }
        return AgentPrincipalReference(
            agentInstanceID: record.id, runtimeSessionID: subject.session.id,
            workspaceSessionID: record.workspaceSessionID, workspaceHostID: host, workspaceHostGeneration: generation)
    }
}
#endif
