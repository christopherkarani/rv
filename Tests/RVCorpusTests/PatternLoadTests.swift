import Foundation
import Testing
import RVDomain
import RVEngine
import RVPacks

/// Owner's Mac, build 32: an ordinary command stopped as "too slow to
/// check" while a release build ran, and ran when retried on a quiet
/// machine. The pattern budget counts work, so load does not decide the
/// verdict: the same long ordinary command allows on a loaded core, and a
/// padded command still ends indeterminate on a fast one, never allow.
@Suite("Pattern budget under load")
struct PatternLoadTests {
    /// A thread clock running a thousand times wall time: every search
    /// looks a thousand times slower than it is.
    private static func loadedCPU() -> @Sendable () -> Double {
        let origin = ContinuousClock.now
        return {
            let parts = (ContinuousClock.now - origin).components
            return (Double(parts.seconds) + Double(parts.attoseconds) / 1e18) * 1000
        }
    }

    /// A thread clock that never moves: only work can stop a search.
    private static let frozenCPU: @Sendable () -> Double = { 0 }

    /// About 1.6 KB of pipes and separators, nothing any pack stops.
    private static let longOrdinary = (0..<24).map {
        "ls -la src/mod\($0) | grep -v test | sort | uniq -c | head -n 5 && echo done\($0);"
    }.joined(separator: " ")

    @Test func aLongOrdinaryCommandAllowsOnALoadedCore() throws {
        #expect((1_000...2_048).contains(Self.longOrdinary.utf8.count))
        let harness = try StressHarness.dayOne()
        for clock in [Self.loadedCPU(), Self.frozenCPU] {
            let result = harness.door(Self.longOrdinary, budget: PatternBudget(cpuNow: clock))
            #expect(result.decision == .allow, "\(describeDecision(result))")
        }
    }

    /// `rm -rrrr…`: one flag padded to 6 KB drives a pack pattern past its
    /// work cap. Indeterminate whatever the clock says, never allow.
    @Test func aPaddedFlagEndsIndeterminateOnAnyCore() throws {
        let harness = try StressHarness.dayOne()
        let padded = "rm -" + String(repeating: "r", count: 6000)
        for clock in [Self.loadedCPU(), Self.frozenCPU] {
            let result = harness.door(padded, budget: PatternBudget(cpuNow: clock))
            #expect(result.decision == .indeterminate(.budgetExhausted), "\(describeDecision(result))")
        }
    }
}
