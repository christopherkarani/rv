#if os(macOS) || os(Linux)
import Foundation
import RVDomain

/// A client's calls on the terminal of one of the workspace's runtimes.
extension WorkspaceSessionSupervisor {
    func subscribeTerminal(
        runtime: UUID,
        client: UUID,
        emit: @escaping @Sendable (TerminalNotice) -> Bool,
        windowNotices: Bool = false,
        replayBatches: Bool = true
    ) -> Result<Void, WorkspaceControlCode> {
        guard let terminal = terminal(runtime) else {
            return .failure(terminalMissing(runtime))
        }
        return terminal.subscribe(client: client, emit: emit, windowNotices: windowNotices, replayBatches: replayBatches)
            .mapError { self.controlCode($0) }
    }

    func activateTerminal(runtime: UUID, client: UUID) {
        terminal(runtime)?.activate(client: client)
    }

    func unsubscribeTerminal(runtime: UUID, client: UUID) -> Result<Void, WorkspaceControlCode> {
        guard let terminal = terminal(runtime) else {
            return .failure(terminalMissing(runtime))
        }
        terminal.detach(client: client)
        return .success(())
    }

    func acquireTerminalInput(runtime: UUID, client: UUID) -> Result<Void, WorkspaceControlCode> {
        guard let terminal = terminal(runtime) else {
            return .failure(terminalMissing(runtime))
        }
        return terminal.acquireInput(client: client).mapError { self.controlCode($0) }
    }

    func releaseTerminalInput(runtime: UUID, client: UUID) -> Result<Void, WorkspaceControlCode> {
        guard let terminal = terminal(runtime) else {
            return .failure(terminalMissing(runtime))
        }
        return terminal.releaseInput(client: client).mapError { self.controlCode($0) }
    }

    func writeTerminal(runtime: UUID, client: UUID, bytes: Data) -> Result<Void, WorkspaceControlCode> {
        guard let terminal = terminal(runtime) else {
            return .failure(terminalMissing(runtime))
        }
        return terminal.writeInput(client: client, bytes: bytes).mapError { self.controlCode($0) }
    }

    func resizeTerminal(
        runtime: UUID,
        client: UUID,
        rows: Int,
        columns: Int
    ) -> Result<Void, WorkspaceControlCode> {
        guard let terminal = terminal(runtime) else {
            return .failure(terminalMissing(runtime))
        }
        return terminal.resize(client: client, rows: rows, columns: columns)
            .mapError { self.controlCode($0) }
    }

    func terminalWindow(runtime: UUID) -> (rows: Int, columns: Int)? {
        terminal(runtime)?.window()
    }

    private func controlCode(_ error: TerminalControlError) -> WorkspaceControlCode {
        switch error {
        case .unavailable: .terminalUnavailable
        case .busy: .terminalBusy
        case .limit: .terminalLimit
        case .invalid: .invalidRequest
        case .prefixCommitted: .terminalPrefixCommitted
        }
    }
}
#endif
