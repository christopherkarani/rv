import Dispatch
import Synchronization

/// Name lookup under a deadline and a budget.
extension EgressProxy {
    /// Longest the proxy waits for one name to resolve. `getaddrinfo` has no
    /// timeout of its own; past this the request is denied `dns-failed`.
    static let resolveTimeout: DispatchTimeInterval = .seconds(10)

    /// Production resolver: `getaddrinfo` under `timeout` and
    /// `budget` (a proxy's own budget, which also draws on the process
    /// ceiling).
    static func boundedResolver(
        budget: EgressResolverBudget, timeout: DispatchTimeInterval = resolveTimeout
    ) -> @Sendable (String, Int) -> [EgressDialCandidate] {
        { host, port in
            resolveWithDeadline(
                host: host, port: port, timeout: timeout, budget: budget, resolve: resolveDialCandidates
            )
        }
    }

    /// Runs `resolve` off the calling thread and waits at most `timeout`,
    /// first for a budget slot and then for the answer.
    /// Fails closed with an empty answer (which `dial` records as
    /// `dns-failed`) when no slot frees in time or the lookup is late. A late
    /// lookup keeps its budget slot until it returns, so a resolver that
    /// hangs every query cannot pile up unbounded blocked threads; its
    /// answer is dropped, never dialed. While the deadline runs a lookup
    /// costs two threads (this caller waiting, a worker in `getaddrinfo`);
    /// past it only the worker stays blocked, bounded by the budget.
    static func resolveWithDeadline(
        host: String,
        port: Int,
        timeout: DispatchTimeInterval,
        budget: EgressResolverBudget,
        startThread: EgressThread.Starter = EgressThread.start,
        resolve: @escaping @Sendable (String, Int) -> [EgressDialCandidate]
    ) -> [EgressDialCandidate] {
        let deadline = DispatchTime.now() + timeout
        guard budget.acquire(until: deadline) else { return [] }
        let answer = Mutex<[EgressDialCandidate]?>(nil)
        let done = DispatchSemaphore(value: 0)
        // Not on GCD's pool: a few slow lookups there would hold up every other one.
        let started = startThread {
            let candidates = resolve(host, port)
            answer.withLock { $0 = candidates }
            budget.release()
            done.signal()
        }
        guard started else {
            budget.release()
            return []
        }
        guard done.wait(timeout: deadline) == .success else { return [] }
        return answer.withLock { $0 } ?? []
    }
}
