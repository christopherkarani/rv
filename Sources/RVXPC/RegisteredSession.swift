import Synchronization

/// The one session a client holds: opened, registered with the server, then
/// shared. Concurrent first callers join the same opening, so nobody is
/// handed a session the server has not registered yet.
package final class RegisteredSession<Session: Sendable>: Sendable {
    private struct State {
        /// Set while it registers too, so `drop` reaches it.
        var live: Session?
        var opening: Task<Session, any Error>?

        /// The opening first: `live` is set before the server knows it.
        mutating func next(starting open: () -> Task<Session, any Error>) -> Next {
            if let opening { return .join(opening) }
            if let live { return .use(live) }
            let started = open()
            opening = started
            return .join(started)
        }

        mutating func takeLive() -> Session? {
            defer { live = nil }
            return live
        }
    }

    private enum Next {
        case use(Session)
        case join(Task<Session, any Error>)
    }

    private let state = Mutex(State())

    package init() {}

    /// The live session, or a new one. `register` must send on the session
    /// it is given: `current` in there would wait for the opening it is part
    /// of, forever.
    package func current(
        open: @escaping @Sendable () async throws -> Session,
        register: @escaping @Sendable (Session) async throws -> Void
    ) async throws -> Session {
        let next = state.withLock {
            $0.next { Task { try await self.establish(open: open, register: register) } }
        }
        switch next {
        case .use(let live): return live
        case .join(let opening): return try await opening.value
        }
    }

    /// Forgets the live session and hands it over to be closed.
    package func drop() -> Session? {
        state.withLock { $0.takeLive() }
    }

    private func establish(
        open: @Sendable () async throws -> Session,
        register: @Sendable (Session) async throws -> Void
    ) async throws -> Session {
        defer { state.withLock { $0.opening = nil } }
        let session = try await open()
        state.withLock { $0.live = session }
        do {
            try await register(session)
        } catch {
            _ = drop()
            throw error
        }
        return session
    }
}
