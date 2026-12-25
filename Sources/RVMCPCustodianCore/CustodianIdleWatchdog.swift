import Synchronization

/// Idle-exit timer, a small copy of RVService's `IdleWatchdog` so the
/// custodian does not link the daemon's module graph. launchd's
/// MachServices entry reactivates the process on the next request.
///
/// It fires only when no request is under way (an owner prompt may stay open
/// far longer than the idle time) and the idle time has passed since the last
/// one ended. Firing and `beginRequest` share one lock, so a request is
/// either finished or refused, never cut off halfway.
public final class CustodianIdleWatchdog: Sendable {
    public static let defaultSeconds = 300

    private struct State {
        var inFlight = 0
        /// Moves with every request, so an older timer finds itself out of date.
        var generation = 0
        var hasFired = false
    }

    private let state = Mutex(State())
    private let interval: Duration
    private let onFire: @Sendable () async -> Void

    public convenience init(
        seconds: Int = CustodianIdleWatchdog.defaultSeconds, onFire: @escaping @Sendable () async -> Void = {}
    ) {
        self.init(interval: .seconds(seconds), onFire: onFire)
    }

    init(interval: Duration, onFire: @escaping @Sendable () async -> Void) {
        self.interval = interval
        self.onFire = onFire
    }

    /// Whether the idle time passed with no request. Final.
    public var hasFired: Bool { state.withLock { $0.hasFired } }

    /// Boot: starts the timer before the first request arrives.
    public func start() { arm(state.withLock { $0.generation }) }

    /// Admits one request. Call it on receipt, before any work. False once
    /// the exit is decided: drop the request.
    public func beginRequest() -> Bool {
        state.withLock { state in
            guard state.hasFired == false else { return false }
            state.inFlight += 1
            state.generation += 1
            return true
        }
    }

    /// Ends one admitted request, after its reply was handed over.
    public func endRequest() {
        let idle = state.withLock { state -> Int? in
            state.inFlight -= 1
            state.generation += 1
            return state.inFlight == 0 ? state.generation : nil
        }
        if let idle { arm(idle) }
    }

    private func arm(_ generation: Int) {
        Task {
            try? await Task.sleep(for: interval)
            let fires = state.withLock { state in
                guard state.inFlight == 0, state.generation == generation, state.hasFired == false else { return false }
                state.hasFired = true
                return true
            }
            if fires { await onFire() }
        }
    }
}
