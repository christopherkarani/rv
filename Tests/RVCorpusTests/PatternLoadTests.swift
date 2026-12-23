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

    /// Owner's Mac, build 34: long ordinary commands stopped as "too slow
    /// to check", quiet and loaded alike. Two of their shapes, made up: a
    /// 2,200-character pipeline of reads (19 pipes, `&&` and `;`) and a
    /// 1,500-character script in a heredoc piped on.
    private static let longPipeline: String = {
        let stages = (0..<19).map { i in
            [
                "grep -n 'pattern\(i)' logs/run-\(i).txt", "sort -k2,2 -t: -n", "uniq -c",
                "awk '{ print $1, $2 }'", "cut -d' ' -f1-3", "head -n 40",
            ][i % 6]
        }
        let pipeline = "cat logs/summary-a.txt logs/summary-b.txt | " + stages.joined(separator: " | ")
        let tail = (0..<26).map { "wc -l logs/part-\($0).txt && sed -n '1,20p' logs/part-\($0).txt" }
        return pipeline + " && " + tail.joined(separator: "; ") + "; echo checked-\(String(repeating: "x", count: 150))"
    }()

    private static let heredocScript: String = {
        let body = (0..<20).map {
            "rows.append({'id': \($0), 'name': 'item-\($0)', 'score': (\($0) * 7) % 13})"
        }
        return "python3 - <<'EOF' | sort -t, -k3 -n | uniq -c | head -n 20\n"
            + "import json\nrows = []\n" + body.joined(separator: "\n")
            + "\nfor row in rows:\n    print(f\"{row['id']},{row['name']},{row['score']}\")\nEOF"
    }()

    @Test func longOrdinaryShapesAllowOnAnyCore() throws {
        #expect((2_100...2_400).contains(Self.longPipeline.utf8.count), "\(Self.longPipeline.utf8.count)")
        #expect(Self.longPipeline.filter { $0 == "|" }.count == 19)
        #expect((1_400...1_700).contains(Self.heredocScript.utf8.count), "\(Self.heredocScript.utf8.count)")
        let harness = try StressHarness.dayOne()
        for command in [Self.longPipeline, Self.heredocScript] {
            for clock in [Self.loadedCPU(), Self.frozenCPU] {
                let result = harness.door(command, budget: PatternBudget(cpuNow: clock))
                #expect(result.decision == .allow, "\(describeDecision(result))")
            }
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
