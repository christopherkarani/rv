#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import RVIsolation

/// The run watch sleeps on events, not a 10 ms timer (19 Dec 2026).
@Suite("Run watch waiter")
struct SessionWatchWaiterTests {
    @Test("nothing happening: it sleeps the cap; a pipe byte wakes it at once")
    func pipe() {
        let waiter = SessionWatchWaiter()
        var ends: [Int32] = [-1, -1]
        #expect(Darwin.pipe(&ends) == 0)
        defer { ends.forEach { close($0) } }
        waiter.watchRead(ends[0])
        var start = ContinuousClock.now
        waiter.wait()
        #expect(ContinuousClock.now - start >= .milliseconds(40))
        // A byte wakes it before the cap. On a loaded CI Mac one wake can
        // be scheduled late, so take the quickest of a few: a waiter that
        // ignored the pipe would sleep the cap every time.
        var quickest = Duration.seconds(1)
        for _ in 0..<5 {
            var byte: UInt8 = 1
            _ = write(ends[1], &byte, 1)
            start = ContinuousClock.now
            waiter.wait()
            quickest = min(quickest, ContinuousClock.now - start)
            _ = read(ends[0], &byte, 1)
        }
        #expect(quickest < .milliseconds(40))
    }

    @Test("a watched process exiting wakes it and asks for a walk")
    func exit() throws {
        var pid: pid_t = 0
        let arguments = ["/bin/sleep", "0.05"]
        var argv = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        #expect(posix_spawn(&pid, "/bin/sleep", nil, nil, &argv, environ) == 0)
        let waiter = SessionWatchWaiter()
        #expect(waiter.shouldWalk())
        #expect(waiter.shouldWalk() == false)
        waiter.watch([pid])
        // Quiet passes at the cap until the exit at ~50 ms asks for a
        // walk, well before the one-second walk.
        let start = ContinuousClock.now
        var walked = false
        for _ in 0..<10 where walked == false {
            waiter.wait()
            walked = waiter.shouldWalk()
        }
        #expect(walked)
        #expect(ContinuousClock.now - start < .milliseconds(500))
        var status: Int32 = 0
        _ = waitpid(pid, &status, 0)
    }

    @Test("a deadline sooner than the cap shortens the sleep")
    func shortLimit() {
        let waiter = SessionWatchWaiter()
        let start = ContinuousClock.now
        waiter.wait(upTo: 0.02)
        #expect(ContinuousClock.now - start < .milliseconds(45))
    }
}
#endif
