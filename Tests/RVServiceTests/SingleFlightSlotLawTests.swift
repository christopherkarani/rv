import Foundation
@testable import RVService
import RVTestLaws
import Testing

/// Laws of `SingleFlightSlot`, the pure cache slot behind
/// `SingleFlightLoader`'s lock.
struct SingleFlightSlotLawTests {
    private final class Flight: Sendable {
        let number: Int
        init(number: Int) { self.number = number }
    }

    private struct Failure: Error, Equatable {}

    private typealias Slot = SingleFlightSlot<Int, Flight>

    private enum Action: CustomStringConvertible {
        case request(key: Int, stamp: Int)
        /// Finish the pick'th outstanding flight, as a success or not.
        case finish(pick: Int, succeeds: Bool)
        case wait(seconds: Int)

        var description: String {
            switch self {
            case .request(let key, let stamp): "request(k\(key), stamp \(stamp))"
            case .finish(let pick, let succeeds): "finish(#\(pick), \(succeeds ? "ok" : "fail"))"
            case .wait(let seconds): "wait(\(seconds)s)"
            }
        }
    }

    private struct Run {
        var slot = Slot.empty
        var now = ContinuousClock.now
        var flights = 0
        /// Launched and not finished: flight, key, stamp.
        var outstanding: [(flight: Flight, key: URL, stamp: TimeInterval)] = []
    }

    private static let retry: Duration = .seconds(60)

    private static func url(_ key: Int) -> URL { URL(fileURLWithPath: "/bundles/\(key)") }

    private static func script(seed: UInt64) -> [Action] {
        var generator = SplitMix64(seed: seed)
        return (0..<3_000).map { _ in
            switch Int.random(in: 0..<10, using: &generator) {
            case 0..<5:
                return .request(key: Int.random(in: 0..<3, using: &generator),
                                stamp: Int.random(in: 0..<2, using: &generator))
            case 5..<8:
                return .finish(pick: Int.random(in: 0..<8, using: &generator), succeeds: Bool.random(using: &generator))
            default:
                return .wait(seconds: Int.random(in: 1...40, using: &generator))
            }
        }
    }

    private static func step(_ run: inout Run, _ action: Action) -> String? {
        switch action {
        case .wait(let seconds):
            run.now = run.now.advanced(by: .seconds(seconds))
            return nil
        case .finish(let pick, let succeeds):
            guard run.outstanding.isEmpty == false else { return nil }
            let (flight, key, stamp) = run.outstanding.remove(at: pick % run.outstanding.count)
            let wasCurrent: Bool
            if case .loading(_, let current) = run.slot { wasCurrent = current === flight } else { wasCurrent = false }
            let before = describe(run.slot)
            run.slot.finish(flight, key: key, stamp: stamp, at: run.now,
                            result: succeeds ? .success(flight.number) : .failure(Failure()))
            if wasCurrent == false, describe(run.slot) != before { return "a replaced flight changed the slot" }
            return nil
        case .request(let key, let stamp):
            let before = run.slot
            var made = 0
            var slot = run.slot
            let next = run.flights + 1
            let request = slot.request(
                key: url(key), stamp: TimeInterval(stamp), now: run.now, retryFailuresAfter: retry,
                newFlight: {
                    made += 1
                    return Flight(number: next)
                })
            run.slot = slot
            run.flights += made
            switch request {
            case .join(let flight):
                guard case .loading(let loadingKey, let current) = before, loadingKey == url(key), current === flight
                else { return "joined a flight the slot did not name for this key" }
            case .launch(let flight):
                if case .loading(let loadingKey, _) = before, loadingKey == url(key) {
                    return "launched a second load of a key already loading"
                }
                guard made == 1, case .loading(_, let current) = run.slot, current === flight
                else { return "launch did not install its flight" }
                run.outstanding.append((flight, url(key), TimeInterval(stamp)))
            case .ready:
                guard case .loaded(let loadedKey, _) = before, loadedKey == url(key) else { return "ready for another key" }
            case .cachedFailure:
                guard case .failed(let failedKey, let failedStamp, let at, _) = before,
                      failedKey == url(key), failedStamp == TimeInterval(stamp), run.now < at.advanced(by: retry)
                else { return "served a failure for another key, stamp, or past the retry" }
            }
            if case .launch = request {} else if made != 0 { return "made a flight without launching it" }
            return nil
        }
    }

    private static func describe(_ slot: Slot) -> String {
        switch slot {
        case .empty: "empty"
        case .loading(let key, let flight): "loading \(key.path) #\(flight.number)"
        case .loaded(let key, let value): "loaded \(key.path) \(value)"
        case .failed(let key, let stamp, let at, _): "failed \(key.path) \(stamp) \(at)"
        }
    }

    @Test(arguments: [1, 2, 3, 4] as [UInt64])
    func oneLoadPerKey_andOnlyTheCurrentFlightIsCached(seed: UInt64) {
        let violations = reducerInvariantViolations(
            from: Run(), actions: Self.script(seed: seed), step: Self.step, invariants: [])
        #expect(violations == [])
    }
}
