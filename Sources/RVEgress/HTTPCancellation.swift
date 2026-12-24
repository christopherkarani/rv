import Synchronization

/// Cooperative cancel for one HTTPS GET. `finish` on the runtime sets it.
public final class HTTPCancellation: Sendable {
    private let state = Mutex(false)

    public init() {}

    public func cancel() {
        state.withLock { $0 = true }
    }

    public var isCancelled: Bool {
        state.withLock { $0 }
    }
}
