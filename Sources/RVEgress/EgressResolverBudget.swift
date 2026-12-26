import Dispatch

/// Caps how many host lookups may be outstanding at once. A lookup that
/// outlives the proxy's deadline still holds its slot until `getaddrinfo`
/// returns. A request that finds the budget spent waits for a slot inside
/// its own resolve deadline, then denies `dns-failed` without resolving.
/// Each proxy owns a `perProxyLimit` budget whose `parent` is
/// `processCeiling`, so a runtime that hangs its own lookups exhausts only
/// its own slots while total blocked threads stay bounded.
final class EgressResolverBudget: Sendable {
    static let perProxyLimit = 32
    static let processCeiling = EgressResolverBudget(limit: 128)

    let limit: Int
    /// Also charged on every acquire; nil for a root budget.
    let parent: EgressResolverBudget?
    private let free: DispatchSemaphore

    init(limit: Int, parent: EgressResolverBudget? = nil) {
        self.limit = limit
        self.parent = parent
        // Counted up from zero: libdispatch traps when a semaphore is freed
        // below the value it was created with, and a hung lookup holds a slot.
        free = DispatchSemaphore(value: 0)
        for _ in 0..<limit { free.signal() }
    }

    /// Takes a slot, waiting for one until `deadline`; without a deadline it does not wait.
    func acquire(until deadline: DispatchTime = .now()) -> Bool {
        guard free.wait(timeout: deadline) == .success else { return false }
        guard parent?.acquire(until: deadline) ?? true else {
            free.signal()
            return false
        }
        return true
    }

    func release() {
        free.signal()
        parent?.release()
    }
}
