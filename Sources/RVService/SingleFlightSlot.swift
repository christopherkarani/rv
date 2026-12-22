import Foundation

/// `SingleFlightLoader`'s cache slot as a pure value: one key loaded,
/// loading, or failed at a stamp. `Flight` is the handle callers join (a
/// Dispatch-backed box in rvd, any class in `SingleFlightSlotLawTests`);
/// only its identity matters here.
enum SingleFlightSlot<Value, Flight: AnyObject>: Sendable where Value: Sendable, Flight: Sendable {
    case empty
    case loading(key: URL, flight: Flight)
    case loaded(key: URL, value: Value)
    case failed(key: URL, stamp: TimeInterval, at: ContinuousClock.Instant, error: any Error)

    /// What one request must do.
    enum Request: Sendable {
        case ready(Value)
        /// A load of this key at this stamp failed less than the retry
        /// interval ago.
        case cachedFailure(any Error)
        /// Wait on the load already running.
        case join(Flight)
        /// Start a load under this new flight; the slot now names it.
        case launch(Flight)
    }

    /// A request for `key` at `stamp`. Anything not served by the slot
    /// (another key, a new stamp, a stale failure) replaces it with a new
    /// flight from `newFlight`.
    mutating func request(
        key: URL, stamp: TimeInterval, now: ContinuousClock.Instant, retryFailuresAfter: Duration,
        newFlight: () -> Flight
    ) -> Request {
        switch self {
        case .loaded(let loadedKey, let value) where loadedKey == key:
            return .ready(value)
        case .failed(let failedKey, let failedStamp, let failedAt, let error)
            where failedKey == key && failedStamp == stamp && now < failedAt.advanced(by: retryFailuresAfter):
            return .cachedFailure(error)
        case .loading(let loadingKey, let flight) where loadingKey == key:
            return .join(flight)
        default:
            let flight = newFlight()
            self = .loading(key: key, flight: flight)
            return .launch(flight)
        }
    }

    /// `flight`'s load ended. Cached only while the slot still names that
    /// flight: a newer key replaced it otherwise.
    mutating func finish(
        _ flight: Flight, key: URL, stamp: TimeInterval, at instant: ContinuousClock.Instant,
        result: Result<Value, any Error>
    ) {
        guard case .loading(_, let current) = self, current === flight else { return }
        switch result {
        case .success(let value): self = .loaded(key: key, value: value)
        case .failure(let error): self = .failed(key: key, stamp: stamp, at: instant, error: error)
        }
    }
}
