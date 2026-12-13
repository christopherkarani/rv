import Foundation
import RVDomain
import RVHooks
@testable import RVService
import RVTestLaws
import Testing

/// Laws of `StopStreaks`, the pure value behind `StopStreakCounter`'s lock,
/// against an unbounded model of the same rule.
struct StopStreakLawTests {
    private struct Stop: CustomStringConvertible {
        let key: Int
        let after: TimeInterval
        var description: String { "stop(\(key), +\(Int(after))s)" }
    }

    private struct Run {
        var streaks = StopStreaks()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        /// The rule with no key bound: count and last stop per key.
        var model: [Int: (count: Int, last: Date)] = [:]
    }

    private static func key(_ index: Int) -> StopStreakKey {
        StopStreakKey(host: .claude, session: SessionID(rawValue: "s\(index)")!, rule: "core.git:reset-hard")
    }

    private static func script(keys: Int, steps: Int, seed: UInt64) -> [Stop] {
        var generator = SplitMix64(seed: seed)
        return (0..<steps).map { _ in
            // Mostly short gaps, sometimes one past the window.
            let long = Int.random(in: 0..<10, using: &generator) == 0
            let after = long
                ? StopStreaks.window + TimeInterval.random(in: 1...600, using: &generator)
                : TimeInterval.random(in: 0...120, using: &generator)
            return Stop(key: Int.random(in: 0..<keys, using: &generator), after: after)
        }
    }

    /// `exact`: every key fits, so the count must equal the model's; else
    /// a forgotten key can only count lower.
    private static func step(_ run: inout Run, _ stop: Stop, exact: Bool) -> String? {
        run.now += stop.after
        let got = run.streaks.record(key(stop.key), now: run.now)
        let previous = run.model[stop.key].flatMap { run.now.timeIntervalSince($0.last) <= StopStreaks.window ? $0 : nil }
        let expected = (previous?.count ?? 0) + 1
        run.model[stop.key] = (expected, run.now)
        if got < 1 { return "count \(got) below 1" }
        if exact, got != expected { return "count \(got), model \(expected)" }
        if got > expected { return "count \(got) above model \(expected)" }
        return nil
    }

    @Test(arguments: [1, 2, 3] as [UInt64])
    func matchesTheModel_whenEveryKeyFits(seed: UInt64) {
        let violations = reducerInvariantViolations(
            from: Run(), actions: Self.script(keys: 20, steps: 2_000, seed: seed),
            step: { Self.step(&$0, $1, exact: true) },
            invariants: [("one entry per key seen", { $0.streaks.streaks.count == $0.model.count })])
        #expect(violations == [])
    }

    @Test(arguments: [4, 5] as [UInt64])
    func staysBounded_andNeverOvercounts(seed: UInt64) {
        let violations = reducerInvariantViolations(
            from: Run(), actions: Self.script(keys: StopStreaks.maximumKeys + 100, steps: 3_000, seed: seed),
            step: { Self.step(&$0, $1, exact: false) },
            invariants: [("bounded", { $0.streaks.streaks.count <= StopStreaks.maximumKeys })])
        #expect(violations == [])
    }
}
