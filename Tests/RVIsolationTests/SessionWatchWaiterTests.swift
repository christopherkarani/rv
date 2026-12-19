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
        waiter.wait(upTo: 0.25)
        #expect(ContinuousClock.now - start >= .milliseconds(200))
        var byte: UInt8 = 1
        _ = write(ends[1], &byte, 1)
        start = ContinuousClock.now
        waiter.wait(upTo: 0.25)
        #expect(ContinuousClock.now - start < .milliseconds(150))
    }

    @Test("a watched process exiting wakes it")
    func exit() throws {
        var pid: pid_t = 0
        let arguments = ["/bin/sleep", "0.05"]
        var argv = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        #expect(posix_spawn(&pid, "/bin/sleep", nil, nil, &argv, environ) == 0)
        let waiter = SessionWatchWaiter()
        waiter.watch([pid])
        // Past the floor: the first event is the exit at ~50 ms.
        let start = ContinuousClock.now
        waiter.wait(upTo: 0.25)
        #expect(ContinuousClock.now - start < .milliseconds(200))
        var status: Int32 = 0
        _ = waitpid(pid, &status, 0)
    }

    @Test("a deadline sooner than the cap shortens the sleep")
    func shortLimit() {
        let waiter = SessionWatchWaiter()
        let start = ContinuousClock.now
        waiter.wait(upTo: 0.02)
        #expect(ContinuousClock.now - start < .milliseconds(150))
    }
}
#endif
