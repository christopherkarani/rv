import Dispatch
import Foundation
import RVDomain
import Testing

@Suite("Locked and OneShot")
struct SharedStateTests {
    @Test func lockedReadsBackWhatWasSet() {
        let locked = Locked(1)
        #expect(locked.value == 1)
        locked.set(2)
        #expect(locked.value == 2)
        let returned = locked.withLock { value -> Int in
            value += 3
            return value * 10
        }
        #expect(returned == 50)
        #expect(locked.value == 5)
    }

    @Test func lockedLosesNoUpdatesAcrossThreads() {
        let counter = Locked(0)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            for _ in 0..<1_000 {
                counter.withLock { $0 += 1 }
            }
        }
        #expect(counter.value == 8_000)
    }

    @Test func lockedWithLockRethrows() {
        struct Refused: Error {}
        let locked = Locked([Int]())
        #expect(throws: Refused.self) {
            try locked.withLock { values in
                values.append(1)
                throw Refused()
            }
        }
        // The change made before the throw stays: there is no rollback.
        #expect(locked.value == [1])
    }

    @Test func oneShotKeepsTheFirstValue() {
        let shot = OneShot<String>()
        #expect(shot.value == nil)
        #expect(shot.fill("first"))
        #expect(shot.fill("second") == false)
        #expect(shot.value == "first")
        #expect(shot.wait(until: .now()) == "first")
    }

    @Test func oneShotWaitTimesOutWhenNothingArrives() {
        let shot = OneShot<Int>()
        #expect(shot.wait(until: .now() + .milliseconds(20)) == nil)
        // A value that arrives after the timeout is still kept.
        shot.fill(7)
        #expect(shot.wait(until: .now()) == 7)
    }

    @Test func oneShotWakesAWaiterOnAnotherThread() {
        let shot = OneShot<Int>()
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 0.01)
            shot.fill(42)
        }
        #expect(shot.wait(until: .now() + .seconds(10)) == 42)
    }

    @Test func oneShotWakesEveryWaiter() {
        let shot = OneShot<Int>()
        let seen = Locked([Int]())
        let group = DispatchGroup()
        for _ in 0..<4 {
            group.enter()
            Thread.detachNewThread {
                if let value = shot.wait(until: .now() + .seconds(10)) {
                    seen.withLock { $0.append(value) }
                }
                group.leave()
            }
        }
        shot.fill(9)
        #expect(group.wait(timeout: .now() + .seconds(15)) == .success)
        #expect(seen.value == [9, 9, 9, 9])
    }

    @Test func oneShotStoresAnOptionalNilAsAValue() throws {
        // `BlockingHTTP` fills nil for a failed exchange: that is an
        // answer, not a timeout.
        let shot = OneShot<Int?>()
        shot.fill(nil)
        let waited = try #require(shot.wait(until: .now()))
        #expect(waited == nil)
    }
}
