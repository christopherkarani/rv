#if os(macOS)
import Dispatch
import Foundation
import Synchronization

/// One request's reply: the first answer or failure, waited on with a timeout.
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

#endif
