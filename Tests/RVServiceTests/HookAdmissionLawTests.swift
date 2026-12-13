@testable import RVService
import RVTestLaws
import Testing

/// Laws of `AdmissionLedger`, the pure bookkeeping behind `HookAdmission`'s
/// lock, under seeded random scripts of arrivals, parks, expiries,
/// releases and time passing.
struct HookAdmissionLawTests {
    private typealias Ledger = AdmissionLedger<UInt64>

    private enum Action: CustomStringConvertible {
        case arrive(deadlineIn: Int)
        case park(pick: Int)
        case expire(pick: Int)
        case release(pick: Int)
        case wait(seconds: Int)

        var description: String {
            switch self {
            case .arrive(let seconds): "arrive(deadline +\(seconds)s)"
            case .park(let pick): "park(#\(pick))"
            case .expire(let pick): "expire(#\(pick))"
            case .release(let pick): "release(#\(pick))"
            case .wait(let seconds): "wait(\(seconds)s)"
            }
        }
    }

    private struct Run {
        var ledger: Ledger
        var now = ContinuousClock.now
        let grace: Duration = .seconds(10)
        /// Arrived and not yet parked, with the instant its slot would end.
        var arrived: [(id: UInt64, abandonAt: ContinuousClock.Instant)] = []
        /// Every id ever parked, in park order.
        var parkOrder: [UInt64] = []
        var leased: [UInt64] = []
    }

    private static func script(seed: UInt64, steps: Int = 3_000) -> [Action] {
        var generator = SplitMix64(seed: seed)
        return (0..<steps).map { _ in
            let pick = Int.random(in: 0..<64, using: &generator)
            switch Int.random(in: 0..<10, using: &generator) {
            case 0..<3: return .arrive(deadlineIn: Int.random(in: 0...20, using: &generator))
            case 3..<5: return .park(pick: pick)
            case 5: return .expire(pick: pick)
            case 6..<9: return .release(pick: pick)
            default: return .wait(seconds: Int.random(in: 1...15, using: &generator))
            }
        }
    }

    /// Checks one step's handed waiters: oldest parked first, each now
    /// holding a slot.
    private static func handedInOrder(_ handed: [Ledger.Waiter], _ before: [UInt64], _ run: Run) -> String? {
        let ids = handed.map(\.id)
        guard ids == Array(before.prefix(ids.count)) else { return "handed \(ids), line was \(before)" }
        for id in ids where run.ledger.leases[id] == nil { return "handed \(id) holds no slot" }
        return nil
    }

    private static func step(_ run: inout Run, _ action: Action) -> String? {
        let line = run.ledger.waiters.map(\.id)
        switch action {
        case .arrive(let seconds):
            let abandonAt = run.now.advanced(by: .seconds(seconds)).advanced(by: run.grace)
            let busyBefore = run.ledger.queued
            let (arrival, handed) = run.ledger.arrive(at: run.now, abandonAt: abandonAt)
            switch arrival {
            case .admitted(let id): run.leased.append(id)
            case .queue(let id): run.arrived.append((id, abandonAt))
            case .busy:
                if busyBefore < run.ledger.maxWaiting, handed.isEmpty { return "busy with room in the queue" }
            }
            run.leased += handed.map(\.id)
            return handedInOrder(handed, line, run)
        case .park(let pick):
            guard run.arrived.isEmpty == false else { return nil }
            let (id, abandonAt) = run.arrived.remove(at: pick % run.arrived.count)
            let (admitted, handed) = run.ledger.park(Ledger.Waiter(id: id, abandonAt: abandonAt, parked: id), at: run.now)
            run.leased += handed.map(\.id)
            if admitted == true { run.leased.append(id) }
            if admitted == nil { run.parkOrder.append(id) }
            return handedInOrder(handed, line, run)
        case .expire(let pick):
            let candidates = run.ledger.waiters.map(\.id) + run.arrived.map(\.id)
            guard candidates.isEmpty == false else { return nil }
            let id = candidates[pick % candidates.count]
            let gone = run.ledger.expire(id)
            if let gone, gone.id != id { return "expired \(id) but removed \(gone.id)" }
            if gone != nil, run.ledger.waiters.contains(where: { $0.id == id }) { return "expired \(id) still waits" }
            return nil
        case .release(let pick):
            guard run.leased.isEmpty == false else { return nil }
            let id = run.leased.remove(at: pick % run.leased.count)
            let handed = run.ledger.release(id, at: run.now)
            run.leased += handed.map(\.id)
            if run.ledger.leases[id] != nil { return "released \(id) still holds a slot" }
            return handedInOrder(handed, line, run)
        case .wait(let seconds):
            run.now = run.now.advanced(by: .seconds(seconds))
            return nil
        }
    }

    private static var invariants: [(name: String, holds: (Run) -> Bool)] { [
        ("running within the cap", { $0.ledger.running <= $0.ledger.maxRunning }),
        ("queue within the cap", { $0.ledger.queued <= $0.ledger.maxWaiting }),
        ("no idle slot while someone waits",
         { $0.ledger.running == $0.ledger.maxRunning || $0.ledger.waiters.isEmpty }),
        ("each id in one place", { run in
            let leased = Set(run.ledger.leases.keys)
            let waiting = Set(run.ledger.waiters.map(\.id))
            let arriving = Set(run.ledger.arriving.keys)
            return leased.isDisjoint(with: waiting) && leased.isDisjoint(with: arriving)
                && waiting.isDisjoint(with: arriving)
        }),
        ("line keeps park order", { run in
            let waiting = run.ledger.waiters.map(\.id)
            return waiting == run.parkOrder.filter { id in waiting.contains(id) }
        }),
    ] }

    @Test(arguments: [(1, 2, 1), (2, 3, 4), (3, 4, 64), (4, 1, 0)] as [(UInt64, Int, Int)])
    func keepsItsLaws(seed: UInt64, running: Int, waiting: Int) {
        let violations = reducerInvariantViolations(
            from: Run(ledger: Ledger(maxRunning: running, maxWaiting: waiting)),
            actions: Self.script(seed: seed), step: Self.step, invariants: Self.invariants)
        #expect(violations == [])
    }

    @Test func aHungLease_isReclaimedAtItsGrace_andCounted() {
        var ledger = Ledger(maxRunning: 1, maxWaiting: 1)
        let start = ContinuousClock.now
        let (first, _) = ledger.arrive(at: start, abandonAt: start.advanced(by: .seconds(5)))
        #expect(first == .admitted(1))
        let (second, _) = ledger.arrive(at: start, abandonAt: start.advanced(by: .seconds(30)))
        #expect(second == .queue(2))
        let (admitted, _) = ledger.park(Ledger.Waiter(id: 2, abandonAt: start.advanced(by: .seconds(30)), parked: 2),
                                        at: start)
        #expect(admitted == nil)
        let early = ledger.reclaim(at: start.advanced(by: .seconds(4))).map(\.id)
        let atGrace = ledger.reclaim(at: start.advanced(by: .seconds(5))).map(\.id)
        #expect(early == [] && atGrace == [2])
        #expect(ledger.abandoned == 1)
        // The hung check's late release frees nothing more.
        let late = ledger.release(1, at: start.advanced(by: .seconds(6))).map(\.id)
        #expect(late == [])
        #expect(ledger.running == 1)
    }

    @Test func anArrivalThatExpiresBeforeParking_isTurnedAway() {
        var ledger = Ledger(maxRunning: 1, maxWaiting: 2)
        let start = ContinuousClock.now
        _ = ledger.arrive(at: start, abandonAt: start.advanced(by: .seconds(60)))
        let (arrival, _) = ledger.arrive(at: start, abandonAt: start.advanced(by: .seconds(60)))
        #expect(arrival == .queue(2))
        let expired = ledger.expire(2)
        #expect(expired == nil)
        let (admitted, handed) = ledger.park(Ledger.Waiter(id: 2, abandonAt: start, parked: 2), at: start)
        #expect(admitted == false)
        #expect(handed.isEmpty)
        #expect(ledger.queued == 0)
    }
}
