@testable import RVService
import RVTestLaws
import Testing

/// Laws of `LiveEventWaiters`, the pure waiter table behind
/// `LiveEventBus`'s lock: every parked wait is resumed exactly once, and a
/// wake that lands before the park is never lost.
struct LiveEventWaiterLawTests {
    private typealias Waiters = LiveEventWaiters<Int, Int>

    private enum Action: CustomStringConvertible {
        case arm(Int, wire: Bool)
        case park(Int)
        case publish
        case wake(Int)
        case drop(Int)

        var description: String {
            switch self {
            case .arm(let id, let wire): "arm(\(id), wire: \(wire))"
            case .park(let id): "park(\(id))"
            case .publish: "publish"
            case .wake(let id): "wake(\(id))"
            case .drop(let id): "drop(\(id))"
            }
        }
    }

    private struct Run {
        var waiters = Waiters()
        /// Ids whose resume is installed and not yet handed back.
        var parked: Set<Int> = []
        /// Ids woken (publish or wake) while armed, before they parked.
        var firedEarly: Set<Int> = []
    }

    private static let maxWire = 3

    private static func script(seed: UInt64) -> [Action] {
        var generator = SplitMix64(seed: seed)
        return (0..<3_000).map { _ in
            let id = Int.random(in: 0..<8, using: &generator)
            switch Int.random(in: 0..<10, using: &generator) {
            case 0..<3: return .arm(id, wire: Bool.random(using: &generator))
            case 3..<5: return .park(id)
            case 5..<7: return .publish
            case 7..<9: return .wake(id)
            default: return .drop(id)
            }
        }
    }

    private static func handBack(_ run: inout Run, _ ids: [Int]) -> String? {
        for id in ids {
            guard run.parked.remove(id) != nil else { return "resumed \(id), which was not parked" }
        }
        return nil
    }

    private static func step(_ run: inout Run, _ action: Action) -> String? {
        switch action {
        case .arm(let id, let wire):
            // Ids are fresh per wait in the bus (a UUID); re-arming a parked id is not a case.
            guard run.parked.contains(id) == false else { return nil }
            let wireBefore = run.waiters.wireCount
            let armed = run.waiters.arm(id, wire: wire, maxWire: maxWire)
            run.firedEarly.remove(id)
            if armed == false, wire == false { return "a non-wire wait was refused" }
            if armed == false, wireBefore < maxWire { return "refused under the wire cap" }
            return nil
        case .park(let id):
            guard run.parked.contains(id) == false else { return nil }
            let armedBefore = run.waiters.waiters[id]
            let resumeNow = run.waiters.park(id, id)
            if resumeNow {
                if case .armed? = armedBefore?.phase { return "an armed wait resumed at once" }
                return nil
            }
            run.parked.insert(id)
            return run.firedEarly.contains(id) ? "parked \(id) after it fired: the wake is lost" : nil
        case .publish:
            for (id, waiter) in run.waiters.waiters {
                if case .armed = waiter.phase { run.firedEarly.insert(id) }
            }
            if let broken = handBack(&run, run.waiters.fireAll()) { return broken }
            return run.parked.isEmpty ? nil : "publish left \(run.parked.sorted()) parked"
        case .wake(let id):
            if case .armed? = run.waiters.waiters[id]?.phase { run.firedEarly.insert(id) }
            if let broken = handBack(&run, run.waiters.wake(id).map { [$0] } ?? []) { return broken }
            return run.parked.contains(id) ? "wake left \(id) parked" : nil
        case .drop(let id):
            // The bus drops only after its own wait returned.
            guard run.parked.contains(id) == false else { return nil }
            run.waiters.drop(id)
            run.firedEarly.remove(id)
            return nil
        }
    }

    @Test(arguments: [1, 2, 3, 4] as [UInt64])
    func everyParkedWaitResumesOnce_andNoWakeIsLost(seed: UInt64) {
        let violations = reducerInvariantViolations(
            from: Run(), actions: Self.script(seed: seed), step: Self.step,
            invariants: [
                ("wire cap", { $0.waiters.wireCount <= Self.maxWire }),
                ("parked ids are waiting", { run in
                    run.parked.allSatisfy { id in
                        if case .waiting? = run.waiters.waiters[id]?.phase { return true }
                        return false
                    }
                }),
            ])
        #expect(violations == [])
    }
}
