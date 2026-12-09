/// Who may send which control op to a workspace host.
///
/// Endpoint possession, component identity and operator permission are
/// separate. A component role says "this is genuine rv code". It never says
/// "a human asked for this". So the table below gives the pinned CLI only
/// what a process running as the owner could already do without rv, and
/// keeps everything that mints new authority behind the operator ceremony.
/// The reasoning, the adversary and the cases are in
/// `docs/security/box-permits.md`; change both together.
///
/// | Class | Ops | Who |
/// |---|---|---|
/// | handshake | hello, capabilities, ping | any component role |
/// | inspect | describeWorkspace, listRuntimes | cli, service, workspace host |
/// | box session | launchRuntime, ensureTerminalRuntime, cancelRuntime, detach, terminal ops | cli |
/// | come home | closeWorkspace | cli |
/// | identity launch | launchAgentRuntime, launchCustomRuntime | nobody: prepare, permit, redeem only |
/// | host event | workspaceClosed, terminal and exit notices | nobody: the host sends these |
///
/// A caller inside a box never reaches this table. The cage has no
/// Unix-domain rule, so it cannot connect to the control socket, and a
/// micro-VM guest has no host socket at all (`Scripts/box-door-proof.py` tries both from inside).
enum WorkspaceOperationAuthorization {
    /// What an op can do, which decides who may send it.
    enum OperationClass: Sendable, Equatable {
        case handshake
        case inspect
        /// Runs or drives a legacy runtime inside the wall. No
        /// `AgentInstance` is minted and no authority leaves the box.
        case boxSession
        /// Closes the workspace, which publishes the box's files home.
        case comeHome
        /// Mints an agent principal. Never direct.
        case identityLaunch
        /// Server-to-client notices. A client that sends one is refused.
        case hostEvent
    }

    static func operationClass(_ operation: WorkspaceControlOp) -> OperationClass {
        switch operation {
        case .hello, .capabilities, .ping:
            return .handshake
        case .describeWorkspace, .listRuntimes:
            return .inspect
        case .launchRuntime, .ensureTerminalRuntime, .cancelRuntime, .detach,
            .subscribeTerminal, .unsubscribeTerminal, .terminalInput,
            .acquireTerminalInput, .releaseTerminalInput, .resizeTerminal:
            return .boxSession
        case .closeWorkspace:
            return .comeHome
        case .launchAgentRuntime, .launchCustomRuntime:
            return .identityLaunch
        case .workspaceClosed, .terminalReplayBegin, .terminalReplay, .terminalReplayEnd,
            .terminalOutput, .terminalInputOwner, .terminalWindow, .runtimeExited, .terminalOverflow:
            return .hostEvent
        }
    }

    static func permits(_ operation: WorkspaceControlOp, peer: PlatformPeerEvidence) -> Bool {
        switch operationClass(operation) {
        case .handshake:
            return peer.componentRole != nil
        case .inspect:
            return peer.componentRole == .cli || peer.componentRole == .service
                || peer.componentRole == .workspaceHost
        case .boxSession, .comeHome:
            return peer.componentRole == .cli
        case .identityLaunch, .hostEvent:
            return false
        }
    }

    /// Second fence for ops that name one runtime. A runtime that came
    /// through the permit ceremony carries an `AgentInstance`, and its
    /// permit authorized only the initial IO mode: attaching to it, typing
    /// into it, resizing it or cancelling it stays denied for every peer.
    /// Legacy runtimes, the ones the CLI launched itself, carry only the
    /// box runtime identity (plan piece 4.4), which the host does not count
    /// here (`AgentInstance.cameThroughPermit`).
    /// The host applies the same fence to `closeWorkspace` while such a
    /// runtime still runs, since coming home would end it.
    static func permits(
        _ operation: WorkspaceControlOp, peer: PlatformPeerEvidence, runtimeHasAgentInstance: Bool
    ) -> Bool {
        guard permits(operation, peer: peer) else { return false }
        return runtimeHasAgentInstance == false
    }
}
