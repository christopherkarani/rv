#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Synchronization
import Testing
@testable import RVIsolation

/// Records every value handed to a slot's `abandoned` hook.
private final class AbandonLedger: Sendable {
    private let values = Mutex<[Int]>([])
    func note(_ value: Int) { values.withLock { $0.append(value) } }
    var seen: [Int] { values.withLock { $0 } }
}

/// Stage C1 of docs/plans/concurrency-json-plan.md: clocked syscalls hand
/// their value back through `DiskImageResultSlot` instead of an
/// `@unchecked Sendable` box. A stop must stay a stop, and a late value
/// must never reach the caller.
@Suite("DiskImageResultSlot", .serialized)
struct DiskImageResultSlotTests {
    @Test func storedValueIsTakenOnce() {
        let slot = DiskImageResultSlot<Int>()
        slot.store(7)
        #expect(slot.take() == 7)
        #expect(slot.take() == nil)
    }

    @Test func takeBeforeStoreIsNil() {
        let slot = DiskImageResultSlot<Int>()
        #expect(slot.take() == nil)
    }

    @Test func valueStoredAfterAbandonGoesToTheHookOnly() {
        let ledger = AbandonLedger()
        let slot = DiskImageResultSlot<Int>(abandoned: { ledger.note($0) })
        slot.abandon()
        slot.store(42)
        #expect(slot.take() == nil)
        #expect(ledger.seen == [42])
    }

    @Test func valueStoredBeforeAbandonGoesToTheHookOnce() {
        let ledger = AbandonLedger()
        let slot = DiskImageResultSlot<Int>(abandoned: { ledger.note($0) })
        slot.store(5)
        slot.abandon()
        #expect(slot.take() == nil)
        // The hook runs off the caller; wait for it (generous: CI is loaded).
        let stop = Date().addingTimeInterval(10)
        while ledger.seen.isEmpty, Date() < stop { Thread.sleep(forTimeInterval: 0.005) }
        #expect(ledger.seen == [5])
    }

    @Test func finishedCallReturnsItsValue() {
        let pool = DiskImageSyscallPool(maxIdle: 1, maxWedged: 1)
        let value = diskImageValue(
            perform: { diskImageWaitForStat(allowance: 1, liveDeadline: { nil }, pool: pool, stat: $0) }
        ) { 123 }
        #expect(value == 123)
    }

    /// A call that outlives its allowance is nil, not a default value, and
    /// its late value goes to `abandoned`, never to the caller.
    @Test func stoppedCallIsNilAndLateValueIsAbandoned() {
        let pool = DiskImageSyscallPool(maxIdle: 1, maxWedged: 1)
        let gate = DispatchSemaphore(value: 0)
        let ledger = AbandonLedger()
        let value = diskImageValue(
            abandoned: { ledger.note($0) },
            perform: { diskImageWaitForStat(allowance: 0.05, liveDeadline: { nil }, pool: pool, stat: $0) }
        ) { () -> Int in
            gate.wait()
            return 9
        }
        #expect(value == nil)
        gate.signal()
        let stop = Date().addingTimeInterval(10)
        while ledger.seen.isEmpty, Date() < stop { Thread.sleep(forTimeInterval: 0.005) }
        #expect(ledger.seen == [9])
    }

    /// Zero allowance starts nothing: nil, and `body` never runs.
    @Test func zeroAllowanceNeverRunsTheBody() {
        let pool = DiskImageSyscallPool(maxIdle: 1, maxWedged: 1)
        let ran = AbandonLedger()
        let value = diskImageValue(
            perform: { diskImageWaitForStat(allowance: 0, liveDeadline: { nil }, pool: pool, stat: $0) }
        ) { () -> Int in
            ran.note(1)
            return 1
        }
        #expect(value == nil)
        #expect(ran.seen.isEmpty)
    }

    /// A failed duplicate is a finished failure, told apart from a stop.
    @Test func failedDuplicateReturnsTheFallbackNotAStop() {
        let pool = DiskImageSyscallPool(maxIdle: 1, maxWedged: 1)
        let value = diskImageValue(
            duplicateFailed: -1,
            performDuplicating: {
                diskImageWaitForStat(duplicating: -1, allowance: 1, liveDeadline: { nil }, pool: pool, $0)
            }
        ) { copy -> Int in
            close(copy)
            return 0
        }
        #expect(value == -1)
    }

    /// With an optional Value, a failed duplicate is `.some(nil)` (a
    /// finished failure), never the outer `nil` that means a stop.
    @Test func optionalFallbackStaysDistinctFromAStop() {
        let pool = DiskImageSyscallPool(maxIdle: 1, maxWedged: 1)
        let value = diskImageValue(
            duplicateFailed: Optional<Int>.none,
            performDuplicating: {
                diskImageWaitForStat(duplicating: -1, allowance: 1, liveDeadline: { nil }, pool: pool, $0)
            }
        ) { copy -> Int? in
            close(copy)
            return 1
        }
        #expect(value != nil)
        #expect(value == .some(nil))
    }

    @Test func duplicatedCallSeesAWorkingDescriptor() throws {
        let path = NSTemporaryDirectory() + "rv-result-slot-\(UUID().uuidString)"
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        try #require(fd >= 0)
        defer { close(fd); unlink(path) }
        let pool = DiskImageSyscallPool(maxIdle: 1, maxWedged: 1)
        let size = diskImageValue(
            performDuplicating: {
                diskImageWaitForStat(duplicating: fd, allowance: 1, liveDeadline: { nil }, pool: pool, $0)
            }
        ) { copy -> Int in
            var status = stat()
            let ok = fstat(copy, &status) == 0
            close(copy)
            return ok ? Int(status.st_size) : -2
        }
        #expect(size == 0)
    }
}
