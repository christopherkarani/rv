import Foundation
import Synchronization

/// Caps rvd's hookEvaluate work: at most `Limits.running` evaluations at
/// once and `Limits.waiting` queued behind them.
///
/// The queue is deep (as deep as the transport's connection cap): a burst
/// of parallel tool calls on an idle machine waits its turn, and a waiter
/// is turned away only when its own hook stops waiting. Each slot is a
/// lease that ends `Limits.hungGrace` after its call's deadline: a check
/// that hangs past that (a dead network mount) no longer counts against
/// the cap, so one hung check never locks every agent out. Its eventual
/// `release` is then a no-op.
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
        /// How long past its call's deadline a slot still counts.
        var hungGrace: Duration = .seconds(10)

        /// One running evaluation per core (at least two), and a queue as
        /// deep as the transport lets connections in.
        static var standard: Limits {
            let cores = ProcessInfo.processInfo.activeProcessorCount
            return Limits(running: max(2, cores), waiting: max(64, cores * 2))
        }
    }

    /// A held slot; give it back with `release(_:)`.
    struct Lease: Sendable, Hashable {
        fileprivate let id: UInt64
    }

    enum Entry: Sendable, Equatable {
        /// Holds a slot; the caller must `release(_:)` it.
        case admitted(Lease)
        /// The queue was full: turned away at once.
        case busy
        /// Queued until the hook's deadline passed.
        case late

        var lease: Lease? {
            if case .admitted(let lease) = self { return lease }
            return nil
        }
    }

    private struct Waiter {
        let id: UInt64
        let abandonAt: ContinuousClock.Instant
        let continuation: CheckedContinuation<Bool, Never>
    }

    private struct State {
        /// Live slots by lease id, with the instant each stops counting.
        var leases: [UInt64: ContinuousClock.Instant] = [:]
        var waiters: [Waiter] = []
        /// Queued but not yet parked (`enqueue` not reached); true once
        /// its deadline already passed.
        var arriving: [UInt64: Bool] = [:]
        var nextID: UInt64 = 0
        /// Slots reclaimed from checks that hung past their lease.
        var abandoned = 0

        var running: Int { leases.count }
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
        self.limits = Limits(
            running: max(1, limits.running), waiting: max(0, limits.waiting), hungGrace: limits.hungGrace)
        self.now = now
        self.sleep = sleep
    }

    /// Running and queued evaluations now.
    var load: (running: Int, waiting: Int) {
        let instant = now()
        let handed = state.withLock { reclaim(&$0, at: instant) }
        resume(handed)
        return state.withLock { ($0.running, $0.queued) }
    }

    /// Slots reclaimed so far from checks that hung past their lease.
    var abandoned: Int { state.withLock { $0.abandoned } }

    /// A slot now, a place in the queue until `deadline`, or `busy`.
    func enter(until deadline: ContinuousClock.Instant) async -> Entry {
        enum Fast { case admitted(UInt64), busy, queue(UInt64) }
        let instant = now()
        let abandonAt = deadline.advanced(by: limits.hungGrace)
        var handed: [Waiter] = []
        let fast: Fast = state.withLock { state in
            handed = reclaim(&state, at: instant)
            state.nextID += 1
            let id = state.nextID
            if state.running < limits.running, state.queued == 0 {
                state.leases[id] = abandonAt
                return .admitted(id)
            }
            if state.queued >= limits.waiting { return .busy }
            state.arriving[id] = false
            return .queue(id)
        }
        resume(handed)
        switch fast {
        case .admitted(let id): return .admitted(Lease(id: id))
        case .busy: return .busy
        case .queue(let id):
            guard instant < deadline else {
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
                enqueue(Waiter(id: id, abandonAt: abandonAt, continuation: continuation))
            }
            return admitted ? .admitted(Lease(id: id)) : .late
        }
    }

    /// Frees `lease`: to the oldest waiter, if any. A lease already
    /// reclaimed (its check hung past it) frees nothing more.
    func release(_ lease: Lease) {
        let instant = now()
        let handed: [Waiter] = state.withLock { state in
            state.leases.removeValue(forKey: lease.id)
            return reclaim(&state, at: instant)
        }
        resume(handed)
    }

    /// Drops leases past their grace and hands every free slot to the
    /// oldest waiters, in order. The caller resumes what it returns.
    private func reclaim(_ state: inout State, at instant: ContinuousClock.Instant) -> [Waiter] {
        let hung = state.leases.filter { $0.value <= instant }.map(\.key)
        for id in hung { state.leases.removeValue(forKey: id) }
        state.abandoned += hung.count
        var handed: [Waiter] = []
        while state.running < limits.running, state.waiters.isEmpty == false {
            let next = state.waiters.removeFirst()
            state.leases[next.id] = next.abandonAt
            handed.append(next)
        }
        return handed
    }

    private func resume(_ handed: [Waiter]) {
        for waiter in handed { waiter.continuation.resume(returning: true) }
    }

    /// Queues `waiter`, admits it at once when a slot freed meanwhile, or
    /// turns it away when its deadline passed before it got here.
    private func enqueue(_ waiter: Waiter) {
        let instant = now()
        var handed: [Waiter] = []
        let admitNow: Bool? = state.withLock { state in
            let expired = state.arriving.removeValue(forKey: waiter.id) ?? true
            if expired { return false }
            handed = reclaim(&state, at: instant)
            if state.running < limits.running, state.waiters.isEmpty {
                state.leases[waiter.id] = waiter.abandonAt
                return true
            }
            state.waiters.append(waiter)
            return nil
        }
        resume(handed)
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
