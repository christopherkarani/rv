#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Synchronization
import Testing
import RVIsolationCore
@testable import RVIsolation

/// A pipe whose write end the test hands to the pool. The read end sees the
/// end of the stream only once every descriptor on the write end is closed,
/// so it proves the pool closed its duplicate without naming a number that
/// another test may have reused.
private struct WatchedPipe: ~Copyable {
    let reader: OwnedDescriptor
    var writer: OwnedDescriptor?

    init() throws {
        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        _ = fcntl(ends[0], F_SETFL, O_NONBLOCK)
        guard let reader = OwnedDescriptor(ends[0]) else { throw POSIXError(.EBADF) }
        self.reader = reader
        writer = OwnedDescriptor(ends[1])
    }

    /// Poll it with `eventually`: a child another test spawns holds a copy of
    /// the write end from its fork to its exec.
    var everyWriterIsClosed: Bool {
        var byte: UInt8 = 0
        return read(reader.raw, &byte, 1) == 0
    }
}

/// Polls `condition` for up to `seconds`; used only to observe a worker
/// that the test itself released finishing its call.
private func eventually(_ seconds: TimeInterval = 30, _ condition: () -> Bool) -> Bool {
    let stop = Date().addingTimeInterval(seconds)
    while Date() < stop {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.005)
    }
    return condition()
}

@Suite("DiskImageSyscallPool", .serialized)
struct DiskImageSyscallPoolTests {
    /// Sequential calls reuse the same worker instead of one thread per call.
    @Test func sequentialCallsReuseABoundedNumberOfThreads() {
        let pool = DiskImageSyscallPool(maxIdle: 2, maxWedged: 2)
        var finished = 0
        for _ in 0..<5_000 {
            if diskImageWaitForStat(allowance: nil, liveDeadline: { nil }, pool: pool, stat: { true }) == true {
                finished += 1
            }
        }
        #expect(finished == 5_000)
        #expect(pool.threadsStarted == 1)
    }

    /// A wedged call returns nil on schedule; the next call runs on a
    /// fresh worker, and the wedged one is reused only after it returns.
    @Test func wedgedCallTimesOutAndNextCallUsesAFreshWorker() {
        let pool = DiskImageSyscallPool(maxIdle: 2, maxWedged: 2)
        let gate = DispatchSemaphore(value: 0)
        let started = Date()
        let wedged = diskImageWaitForStat(allowance: 0.1, liveDeadline: { nil }, pool: pool) {
            gate.wait()
            return true
        }
        let elapsed = Date().timeIntervalSince(started)
        #expect(wedged == nil)
        #expect(elapsed >= 0.1)
        #expect(elapsed < DiskImageCancelBudget.returnBound)
        #expect(pool.wedgedCount == 1)

        #expect(diskImageWaitForStat(allowance: 30, liveDeadline: { nil }, pool: pool) { true } == true)
        #expect(pool.threadsStarted == 2)

        gate.signal()
        #expect(eventually { pool.wedgedCount == 0 })
        // Both workers are idle again; no third thread is needed.
        #expect(diskImageWaitForStat(allowance: 30, liveDeadline: { nil }, pool: pool) { true } == true)
        #expect(pool.threadsStarted == 2)
    }

    /// A live deadline that arms mid-call still stops the wait.
    @Test func liveDeadlineArmingDuringTheCallStopsTheWait() {
        let pool = DiskImageSyscallPool(maxIdle: 2, maxWedged: 2)
        let gate = DispatchSemaphore(value: 0)
        let armedAt = Date().addingTimeInterval(0.1)
        let started = Date()
        let result = diskImageWaitForStat(
            allowance: nil,
            liveDeadline: { Date() >= armedAt ? armedAt : nil },
            pool: pool
        ) {
            gate.wait()
            return true
        }
        #expect(result == nil)
        #expect(Date().timeIntervalSince(started) < DiskImageCancelBudget.returnBound)
        gate.signal()
        #expect(eventually { pool.wedgedCount == 0 })
    }

    /// Once `maxWedged` workers are stuck, a new call fails closed at once
    /// without running its body or starting a thread.
    @Test func wedgedCapFailsClosedWithoutStartingTheCall() {
        let pool = DiskImageSyscallPool(maxIdle: 2, maxWedged: 2)
        let gate = DispatchSemaphore(value: 0)
        for _ in 0..<2 {
            #expect(diskImageWaitForStat(allowance: 0.05, liveDeadline: { nil }, pool: pool) {
                gate.wait()
                return true
            } == nil)
        }
        #expect(pool.wedgedCount == 2)
        #expect(pool.threadsStarted == 2)

        let ran = Mutex(false)
        let started = Date()
        // A call that waited at all would run out this allowance.
        let allowance: TimeInterval = 30
        let refused = diskImageWaitForStat(allowance: allowance, liveDeadline: { nil }, pool: pool) {
            ran.withLock { $0 = true }
            return true
        }
        #expect(refused == nil)
        #expect(Date().timeIntervalSince(started) < allowance)
        #expect(ran.withLock { $0 } == false)
        #expect(pool.threadsStarted == 2)

        gate.signal()
        gate.signal()
        #expect(eventually { pool.wedgedCount == 0 })
        #expect(diskImageWaitForStat(allowance: 30, liveDeadline: { nil }, pool: pool) { true } == true)
        #expect(pool.threadsStarted == 2)
    }

    /// The worker closes the duplicate, and only that one, before the caller
    /// has its answer.
    @Test func completedCallClosesTheDuplicate() throws {
        let pool = DiskImageSyscallPool(maxIdle: 2, maxWedged: 2)
        var pipe = try WatchedPipe()
        let fd = pipe.writer?.raw ?? -1
        try #require(fd >= 0)
        let result = diskImageWaitForStat(duplicating: fd, allowance: 30, liveDeadline: { nil }, pool: pool) { copy in
            copy != fd && fcntl(copy, F_GETFD) != -1
        }
        #expect(result == true)
        let closedTooMuch = pipe.everyWriterIsClosed
        #expect(closedTooMuch == false)
        pipe.writer = nil
        let closed = eventually { pipe.everyWriterIsClosed }
        #expect(closed)
    }

    /// An abandoned call leaves the duplicate open for the worker, which
    /// closes it when its call finally returns.
    @Test func abandonedCallLeavesTheDuplicateToTheWorker() throws {
        let pool = DiskImageSyscallPool(maxIdle: 2, maxWedged: 2)
        var pipe = try WatchedPipe()
        let fd = pipe.writer?.raw ?? -1
        try #require(fd >= 0)
        let entered = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)
        let result = diskImageWaitForStat(duplicating: fd, allowance: 0.05, liveDeadline: { nil }, pool: pool) { _ in
            entered.signal()
            gate.wait()
            return true
        }
        #expect(result == nil)
        entered.wait()
        pipe.writer = nil
        let closedUnderTheWorker = pipe.everyWriterIsClosed
        #expect(closedUnderTheWorker == false)
        gate.signal()
        let closed = eventually { pipe.everyWriterIsClosed }
        #expect(closed)
        #expect(eventually { pool.wedgedCount == 0 })
    }

    /// A refused call never hands the duplicate to a body, and closes it.
    @Test func refusedDuplicatingCallDoesNotRunTheBody() throws {
        let pool = DiskImageSyscallPool(maxIdle: 1, maxWedged: 1)
        let gate = DispatchSemaphore(value: 0)
        #expect(diskImageWaitForStat(allowance: 0.05, liveDeadline: { nil }, pool: pool) {
            gate.wait()
            return true
        } == nil)
        var pipe = try WatchedPipe()
        let fd = pipe.writer?.raw ?? -1
        try #require(fd >= 0)
        let ran = Mutex(false)
        let result = diskImageWaitForStat(duplicating: fd, allowance: 30, liveDeadline: { nil }, pool: pool) { _ in
            ran.withLock { $0 = true }
            return true
        }
        #expect(result == nil)
        #expect(ran.withLock { $0 } == false)
        pipe.writer = nil
        let closed = eventually { pipe.everyWriterIsClosed }
        #expect(closed)
        gate.signal()
        #expect(eventually { pool.wedgedCount == 0 })
    }

    /// An idle worker beyond its idle timeout exits; the next call starts
    /// a replacement instead of finding a dead worker in the idle list.
    @Test func idleWorkerRetiresAndIsReplaced() {
        let pool = DiskImageSyscallPool(maxIdle: 1, maxWedged: 1, idleTimeout: 0.05)
        #expect(diskImageWaitForStat(allowance: 30, liveDeadline: { nil }, pool: pool) { true } == true)
        #expect(eventually { pool.idleCount == 0 })
        #expect(diskImageWaitForStat(allowance: 30, liveDeadline: { nil }, pool: pool) { true } == true)
        #expect(pool.threadsStarted == 2)
    }
}
