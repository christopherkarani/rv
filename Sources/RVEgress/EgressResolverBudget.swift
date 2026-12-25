import Synchronization

/// Caps how many host lookups may be outstanding at once. A lookup that
/// outlives the proxy's deadline still holds its slot until `getaddrinfo`
/// returns; once the budget is spent, new requests deny `dns-failed`
/// without resolving. Each proxy owns a `perProxyLimit` budget whose
/// `parent` is `processCeiling`, so a runtime that hangs its own lookups
/// exhausts only its own slots while total blocked threads stay bounded.
final class EgressResolverBudget: Sendable {
    static let perProxyLimit = 32
    static let processCeiling = EgressResolverBudget(limit: 128)

    let limit: Int
    /// Also charged on every acquire; nil for a root budget.
    let parent: EgressResolverBudget?
    private let inFlight = Mutex(0)

    init(limit: Int, parent: EgressResolverBudget? = nil) {
        self.limit = limit
        self.parent = parent
    }

    func acquire() -> Bool {
        let local = inFlight.withLock { count in
            guard count < limit else { return false }
            count += 1
            return true
        }
        guard local else { return false }
        guard parent?.acquire() ?? true else {
            inFlight.withLock { $0 -= 1 }
            return false
        }
        return true
    }

    func release() {
        inFlight.withLock { $0 -= 1 }
        parent?.release()
    }
}
