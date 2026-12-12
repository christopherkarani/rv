import Foundation
import Synchronization

/// Caps rvd's hookEvaluate work: at most `Limits.running` evaluations at
/// once and `Limits.waiting` queued behind them.
///
/// Under heavy load each extra evaluation only slows every other one, and
/// work the hook has given up on queued new calls behind it. So a call
/// that finds the queue full is turned away at once (`busy`), and a queued
/// call that is still waiting when its hook stops waiting is dropped
/// (`late`). Either way `HookDoor` sends the timeout deny it already sends
/// for a late reply: fail closed, never allow, and the C hook renders it
/// like any other stop. Hello never comes here.
///
/// Slots pass first in, first out; a released slot goes straight to the
/// oldest waiter.
final class HookAdmission: Sendable {
    struct Limits: Sendable, Equatable {
        var running: Int
        var waiting: Int

        /// One running evaluation per core (at least two), and a short
        /// queue of two per core (at least four).
        static var standard: Limits {
            let cores = ProcessInfo.processInfo.activeProcessorCount
            return Limits(running: max(2, cores), waiting: max(4, cores * 2))
        }
    }

    enum Entry: Sendable, Equatable {
        /// Holds a slot; the caller must `release()` it.
        case admitted
        /// The queue was full: turned away at once.
        case busy
        /// Queued until the hook's deadline passed.
        case late
    }

    private struct Waiter {
        let id: UInt64
        let continuation: CheckedContinuation<Bool, Never>
    }

    private struct State {
        var running = 0
        var waiters: [Waiter] = []
        /// Queued but not yet parked (`enqueue` not reached); true once
        /// its deadline already passed.
        var arriving: [UInt64: Bool] = [:]
        var nextID: UInt64 = 0

        var queued: Int { waiters.count + arriving.count }
    }

    let limits: Limits
    private let state = Mutex(State())
    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleep: @Sendable (ContinuousClock.Instant) async -> Void

    /// `sleep` returns at the instant given (or when cancelled); tests
    /// substitute one that returns at once.
    init(
        limits: Limits = .standard,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        sleep: @escaping @Sendable (ContinuousClock.Instant) async -> Void = {
            try? await Task.sleep(until: $0, clock: .continuous)
        }
    ) {
        self.limits = Limits(running: max(1, limits.running), waiting: max(0, limits.waiting))
        self.now = now
        self.sleep = sleep
    }

    /// Running and queued evaluations now.
    var load: (running: Int, waiting: Int) {
        state.withLock { ($0.running, $0.queued) }
    }

    /// A slot now, a place in the queue until `deadline`, or `busy`.
    func enter(until deadline: ContinuousClock.Instant) async -> Entry {
        enum Fast { case admitted, busy, queue(UInt64) }
        let fast: Fast = state.withLock { state in
            if state.running < limits.running, state.queued == 0 {
                state.running += 1
                return .admitted
            }
            if state.queued >= limits.waiting { return .busy }
            state.nextID += 1
            state.arriving[state.nextID] = false
            return .queue(state.nextID)
        }
        switch fast {
        case .admitted: return .admitted
        case .busy: return .busy
        case .queue(let id):
            guard now() < deadline else {
                state.withLock { _ = $0.arriving.removeValue(forKey: id) }
                return .late
            }
            let sleep = self.sleep
            let timer = Task { [weak self] in
                await sleep(deadline)
                guard Task.isCancelled == false else { return }
                self?.expire(id)
            }
            defer { timer.cancel() }
            let admitted = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                enqueue(Waiter(id: id, continuation: continuation))
            }
            return admitted ? .admitted : .late
        }
    }

    /// Frees a slot held by an `admitted` entry: to the oldest waiter, if any.
    func release() {
        let next: Waiter? = state.withLock { state in
            if state.waiters.isEmpty {
                state.running = max(0, state.running - 1)
                return nil
            }
            return state.waiters.removeFirst()
        }
        next?.continuation.resume(returning: true)
    }

    /// Queues `waiter`, admits it at once when a slot freed meanwhile, or
    /// turns it away when its deadline passed before it got here.
    private func enqueue(_ waiter: Waiter) {
        let admitNow: Bool? = state.withLock { state in
            let expired = state.arriving.removeValue(forKey: waiter.id) ?? true
            if expired { return false }
            if state.running < limits.running, state.waiters.isEmpty {
                state.running += 1
                return true
            }
            state.waiters.append(waiter)
            return nil
        }
        if let admitNow { waiter.continuation.resume(returning: admitNow) }
    }

    /// The waiter's hook stopped waiting: out of the queue, turned away.
    private func expire(_ id: UInt64) {
        let gone: Waiter? = state.withLock { state in
            if state.arriving[id] != nil {
                state.arriving[id] = true
                return nil
            }
            guard let index = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
            return state.waiters.remove(at: index)
        }
        gone?.continuation.resume(returning: false)
    }
}
