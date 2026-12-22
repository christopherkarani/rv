import Foundation
import RVDomain
@testable import RVService
import RVTestLaws
import Testing

/// Laws of `ProposalPrompts`, the pure value behind `ProposalPromptLimiter`.
struct ProposalPromptLawTests {
    private enum Action: CustomStringConvertible {
        case begin(Int, after: TimeInterval)
        case end(Int)

        var description: String {
            switch self {
            case .begin(let id, let after): "begin(p-\(id), +\(after)s)"
            case .end(let id): "end(p-\(id))"
            }
        }
    }

    private struct Run {
        var prompts = ProposalPrompts()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        /// Start of the last prompt each id was granted.
        var granted: [Int: Date] = [:]
        var showing: Set<Int> = []
    }

    private static func script(seed: UInt64) -> [Action] {
        var generator = SplitMix64(seed: seed)
        return (0..<2_000).map { _ in
            let id = Int.random(in: 1...4, using: &generator)
            return Bool.random(using: &generator)
                ? .begin(id, after: Double(Int.random(in: 0...6, using: &generator)))
                : .end(id)
        }
    }

    private static func step(_ run: inout Run, _ action: Action) -> String? {
        switch action {
        case .end(let id):
            run.prompts.end(ProposalID(number: id))
            run.showing.remove(id)
            return nil
        case .begin(let id, let after):
            run.now += after
            let got = run.prompts.begin(ProposalID(number: id), now: run.now)
            let free = run.showing.contains(id) == false
                && run.granted[id].map { run.now.timeIntervalSince($0) >= ProposalPrompts.interval } ?? true
            if got {
                run.granted[id] = run.now
                run.showing.insert(id)
            }
            return got == free ? nil : "begin \(got), rule says \(free)"
        }
    }

    @Test(arguments: [1, 2, 3] as [UInt64])
    func onePromptAtATime_atMostOnePerInterval(seed: UInt64) {
        let violations = reducerInvariantViolations(
            from: Run(), actions: Self.script(seed: seed), step: Self.step,
            invariants: [("in flight matches the model",
                          { Set($0.prompts.inFlight) == Set($0.showing.map { ProposalID(number: $0) }) })])
        #expect(violations == [])
    }

    @Test func endIsIdempotent() {
        var once = ProposalPrompts()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        _ = once.begin(ProposalID(number: 1), now: now)
        once.end(ProposalID(number: 1))
        var twice = once
        twice.end(ProposalID(number: 1))
        #expect(once == twice)
    }

    @Test func aClockThatWentBack_doesNotBlockForever() {
        var prompts = ProposalPrompts()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let first = prompts.begin(ProposalID(number: 1), now: now)
        prompts.end(ProposalID(number: 1))
        let afterTheClockWentBack = prompts.begin(ProposalID(number: 1), now: now - 3_600)
        #expect(first && afterTheClockWentBack)
    }
}

/// Laws of `RepeatThrottle` (rvd.log report rate).
struct RepeatThrottleLawTests {
    @Test(arguments: [1, 2, 3] as [UInt64])
    func goesAreAtLeastAnIntervalApart_andNoneIsHeldLonger(seed: UInt64) {
        var generator = SplitMix64(seed: seed)
        let gaps = (0..<2_000).map { _ in TimeInterval(Int.random(in: 0...30, using: &generator)) }
        var lastGo: Date?
        let violations = reducerInvariantViolations(
            from: (throttle: RepeatThrottle(interval: 60), now: Date(timeIntervalSince1970: 1_800_000_000)),
            actions: gaps,
            step: { run, gap in
                run.now += gap
                let due = run.throttle.due(now: run.now)
                let expected = lastGo.map { run.now.timeIntervalSince($0) >= 60 } ?? true
                if due { lastGo = run.now }
                return due == expected ? nil : "due \(due), rule says \(expected)"
            },
            invariants: [])
        #expect(violations == [])
    }

    @Test func aClockThatWentBack_letsTheNextGoThrough() {
        var throttle = RepeatThrottle(interval: 60)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let goes = [now, now + 1, now - 3_600].map { throttle.due(now: $0) }
        #expect(goes == [true, false, true])
    }
}
