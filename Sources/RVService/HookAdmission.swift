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

    private typealias Waiter = AdmissionLedger<CheckedContinuation<Bool, Never>>.Waiter

    let limits: Limits
    private let state: Mutex<AdmissionLedger<CheckedContinuation<Bool, Never>>>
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
        self.state = Mutex(AdmissionLedger(maxRunning: self.limits.running, maxWaiting: self.limits.waiting))
        self.now = now
        self.sleep = sleep
    }

    /// Running and queued evaluations now.
    var load: (running: Int, waiting: Int) {
        let instant = now()
        let handed = state.withLock { $0.reclaim(at: instant) }
        resume(handed)
        return state.withLock { ($0.running, $0.queued) }
    }

    /// Slots reclaimed so far from checks that hung past their lease.
    var abandoned: Int { state.withLock { $0.abandoned } }

    /// A slot now, a place in the queue until `deadline`, or `busy`.
    func enter(until deadline: ContinuousClock.Instant) async -> Entry {
        let instant = now()
        let abandonAt = deadline.advanced(by: limits.hungGrace)
        let (fast, handed) = state.withLock { $0.arrive(at: instant, abandonAt: abandonAt) }
        resume(handed)
        switch fast {
        case .admitted(let id): return .admitted(Lease(id: id))
        case .busy: return .busy
        case .queue(let id):
            guard instant < deadline else {
                state.withLock { $0.forgetArrival(id) }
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
                enqueue(Waiter(id: id, abandonAt: abandonAt, parked: continuation))
            }
            return admitted ? .admitted(Lease(id: id)) : .late
        }
    }

    /// Frees `lease`: to the oldest waiter, if any. A lease already
    /// reclaimed (its check hung past it) frees nothing more.
    func release(_ lease: Lease) {
        let instant = now()
        let handed = state.withLock { $0.release(lease.id, at: instant) }
        resume(handed)
    }

    private func resume(_ handed: [Waiter]) {
        for waiter in handed { waiter.parked.resume(returning: true) }
    }

    /// Queues `waiter`, admits it at once when a slot freed meanwhile, or
    /// turns it away when its deadline passed before it got here.
    private func enqueue(_ waiter: Waiter) {
        let instant = now()
        let (admitNow, handed) = state.withLock { $0.park(waiter, at: instant) }
        resume(handed)
        if let admitNow { waiter.parked.resume(returning: admitNow) }
    }

    /// The waiter's hook stopped waiting: out of the queue, turned away.
    private func expire(_ id: UInt64) {
        let gone = state.withLock { $0.expire(id) }
        gone?.parked.resume(returning: false)
    }
}

/// `HookAdmission`'s bookkeeping as a pure value: who holds a slot, who
/// waits, in what order. `Parked` is what a waiter is resumed through (a
/// continuation in rvd, a plain id in `HookAdmissionLawTests`). Every
/// method returns the waiters it handed a slot to; the caller resumes them
/// outside the lock.
struct AdmissionLedger<Parked>: Sendable where Parked: Sendable {
    struct Waiter: Sendable {
        let id: UInt64
        let abandonAt: ContinuousClock.Instant
        let parked: Parked
    }

    /// What `arrive` decided without waiting.
    enum Arrival: Sendable, Equatable {
        case admitted(UInt64)
        case busy
        /// Queued under this id; `park` it (or `forgetArrival` it).
        case queue(UInt64)
    }

    let maxRunning: Int
    let maxWaiting: Int
    /// Live slots by lease id, with the instant each stops counting.
    private(set) var leases: [UInt64: ContinuousClock.Instant] = [:]
    private(set) var waiters: [Waiter] = []
    /// Queued but not yet parked; true once its deadline already passed.
    private(set) var arriving: [UInt64: Bool] = [:]
    private(set) var nextID: UInt64 = 0
    /// Slots reclaimed from checks that hung past their lease.
    private(set) var abandoned = 0

    init(maxRunning: Int, maxWaiting: Int) {
        self.maxRunning = maxRunning
        self.maxWaiting = maxWaiting
    }

    var running: Int { leases.count }
    var queued: Int { waiters.count + arriving.count }

    /// Drops leases past their grace and hands every free slot to the
    /// oldest waiters, in order.
    mutating func reclaim(at instant: ContinuousClock.Instant) -> [Waiter] {
        let hung = leases.filter { $0.value <= instant }.map(\.key)
        for id in hung { leases.removeValue(forKey: id) }
        abandoned += hung.count
        var handed: [Waiter] = []
        while running < maxRunning, waiters.isEmpty == false {
            let next = waiters.removeFirst()
            leases[next.id] = next.abandonAt
            handed.append(next)
        }
        return handed
    }

    /// A new call: a slot when one is free and nobody queues ahead, a
    /// place in the queue while it has room, else `busy`.
    mutating func arrive(
        at instant: ContinuousClock.Instant, abandonAt: ContinuousClock.Instant
    ) -> (Arrival, handed: [Waiter]) {
        let handed = reclaim(at: instant)
        nextID += 1
        let id = nextID
        if running < maxRunning, queued == 0 {
            leases[id] = abandonAt
            return (.admitted(id), handed)
        }
        if queued >= maxWaiting { return (.busy, handed) }
        arriving[id] = false
        return (.queue(id), handed)
    }

    /// A queued call that gave up before it parked.
    mutating func forgetArrival(_ id: UInt64) {
        arriving.removeValue(forKey: id)
    }

    /// Frees `id`'s slot (nothing if it was already reclaimed).
    mutating func release(_ id: UInt64, at instant: ContinuousClock.Instant) -> [Waiter] {
        leases.removeValue(forKey: id)
        return reclaim(at: instant)
    }

    /// Parks an arrived waiter. `true`: admitted at once (a slot freed
    /// meanwhile); `false`: its deadline passed before it got here; nil:
    /// now waiting in line.
    mutating func park(_ waiter: Waiter, at instant: ContinuousClock.Instant) -> (Bool?, handed: [Waiter]) {
        let expired = arriving.removeValue(forKey: waiter.id) ?? true
        if expired { return (false, []) }
        let handed = reclaim(at: instant)
        if running < maxRunning, waiters.isEmpty {
            leases[waiter.id] = waiter.abandonAt
            return (true, handed)
        }
        waiters.append(waiter)
        return (nil, handed)
    }

    /// The waiter's hook stopped waiting. Returns it when it was in line
    /// (the caller turns it away); one still arriving is marked so `park`
    /// turns it away.
    mutating func expire(_ id: UInt64) -> Waiter? {
        if arriving[id] != nil {
            arriving[id] = true
            return nil
        }
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
        return waiters.remove(at: index)
    }
}
