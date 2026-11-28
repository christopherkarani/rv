import Foundation
import RVPolicy
import Synchronization

/// `realpath` for the hook path: run on a utility queue, never on the
/// cooperative pool, and given up on after `limit` (or the hook deadline's
/// remaining time, when that is shorter). Given up on means nil, so a
/// repo-scoped allowlist entry does not match: the deny stands.
enum BoundedRealpath {
    static let limit: Duration = .milliseconds(250)
    private static let queue = DispatchQueue(label: "rv.allowlist.realpath", qos: .userInitiated, attributes: .concurrent)

    static func resolve(_ path: String, limit: Duration = BoundedRealpath.limit) async -> String? {
        let remaining = HookDeadline.current.map { ContinuousClock.now.duration(to: $0.expiresAt) } ?? limit
        let wait = min(limit, max(.zero, remaining))
        guard wait > .zero else { return nil }
        let once = Once()
        return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            @Sendable func finish(_ value: String?) {
                if once.claim() { continuation.resume(returning: value) }
            }
            queue.async { finish(AllowlistWorkspace.canonical(path)) }
            let nanos = wait.components.seconds * 1_000_000_000 + wait.components.attoseconds / 1_000_000_000
            queue.asyncAfter(deadline: .now() + .nanoseconds(Int(nanos))) { finish(nil) }
        }
    }
}

/// True for the first caller only.
private final class Once: Sendable {
    private let done = Mutex(false)

    func claim() -> Bool {
        done.withLock { done in
            guard done == false else { return false }
            done = true
            return true
        }
    }
}
