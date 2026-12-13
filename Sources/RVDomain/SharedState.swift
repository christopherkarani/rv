import Foundation
import Synchronization

// The two shared-state primitives the plan in docs/plans/concurrency-json-plan.md
// (stage C2) puts in RVDomain, because RVIsolation, RVService, RVLaya, RVCLI
// and RVMCP all need them. Both are checked `Sendable`: every stored property
// is a `let` of a `Sendable` type, so neither needs `@unchecked`.

/// A value shared by reference between threads. Every read and write holds
/// one `Mutex`.
///
/// `Mutex` is `~Copyable`, so a struct holding one cannot be captured by an
/// escaping closure and still read elsewhere. Callbacks such as a directory
/// enumerator's error handler, a pipe's readability handler or a worker
/// thread's body need a reference; this is that reference, in place of a
/// per-site `final class …Box: @unchecked Sendable` around an `NSLock`.
public final class Locked<Value: Sendable>: Sendable {
    private let storage: Mutex<Value>

    public init(_ initial: Value) {
        storage = Mutex(initial)
    }

    /// Runs `body` with the lock held. `body` must not take another lock
    /// that some other path takes while holding this one.
    public func withLock<Result, Failure: Error>(
        _ body: (inout sending Value) throws(Failure) -> sending Result
    ) throws(Failure) -> sending Result {
        try storage.withLock(body)
    }

    /// A copy of the current value.
    public var value: Value {
        storage.withLock { $0 }
    }

    /// Replaces the value.
    public func set(_ newValue: Value) {
        storage.withLock { $0 = newValue }
    }
}

/// A value delivered once, by one thread, to a thread that waits for it
/// with a deadline.
///
/// The first `fill` wins and every later one is ignored, so a late answer
/// can never replace the one a waiter already took. A wait that times out
/// returns `nil`; it does not mean the value will never come.
public final class OneShot<Value: Sendable>: Sendable {
    private enum State: Sendable {
        case empty
        case filled(Value)
    }

    private let state = Mutex<State>(.empty)
    private let arrived = DispatchSemaphore(value: 0)

    public init() {}

    /// Stores `value` if nothing is stored yet and wakes the waiters.
    /// Returns false, storing nothing, when a value was already stored.
    @discardableResult
    public func fill(_ value: Value) -> Bool {
        let first = state.withLock { state -> Bool in
            guard case .empty = state else { return false }
            state = .filled(value)
            return true
        }
        if first { arrived.signal() }
        return first
    }

    /// The stored value, or nil when `deadline` passes first.
    public func wait(until deadline: DispatchTime) -> Value? {
        guard arrived.wait(timeout: deadline) == .success else { return nil }
        // Hand the wake on, so every later wait also returns at once.
        arrived.signal()
        return value
    }

    /// The stored value now, without waiting.
    public var value: Value? {
        state.withLock { state -> Value? in
            guard case .filled(let value) = state else { return nil }
            return value
        }
    }
}
