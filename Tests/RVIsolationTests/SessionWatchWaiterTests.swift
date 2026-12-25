#if os(macOS) || os(Linux)
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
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
        #expect(Foundation.pipe(&ends) == 0)
        defer { ends.forEach { close($0) } }
        waiter.watchRead(ends[0])
        let start = ContinuousClock.now
        #expect(waiter.wait() == false)
        #expect(ContinuousClock.now - start >= .milliseconds(40))
        // Ask what ended the sleep, not how long it took: on a loaded CI Mac
        // every wake can be scheduled later than the cap. A waiter that
        // ignored the pipe would run out its time and answer false.
        for _ in 0..<5 {
            var byte: UInt8 = 1
            #expect(write(ends[1], &byte, 1) == 1)
            #expect(waiter.wait())
            #expect(read(ends[0], &byte, 1) == 1)
        }
    }

    @Test("a watched process exiting wakes it and asks for a walk")
    func exit() throws {
        var pid: pid_t = 0
        let arguments = ["/bin/sleep", "60"]
        var argv = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        try #require(posix_spawn(&pid, "/bin/sleep", nil, nil, &argv, environ) == 0 && pid > 1)
        let waiter = SessionWatchWaiter()
        #expect(waiter.shouldWalk())
        #expect(waiter.shouldWalk() == false)
        waiter.watch([pid])
        // The process is all this waiter watches, so a wake is its exit and
        // not the one-second walk.
        #expect(kill(pid, SIGKILL) == 0)
        var woken = false
        for _ in 0..<100 where woken == false { woken = waiter.wait() }
        #expect(woken)
        #expect(waiter.shouldWalk())
        var status: Int32 = 0
        _ = waitpid(pid, &status, 0)
    }

    @Test("a deadline sooner than the cap shortens the sleep")
    func shortLimit() {
        let waiter = SessionWatchWaiter()
        // A busy Mac can wake any one sleep late, but a waiter that ignored
        // the limit would sleep the 50 ms cap every time.
        var shortened = false
        for _ in 0..<100 where shortened == false {
            let start = ContinuousClock.now
            waiter.wait(upTo: 0.02)
            shortened = ContinuousClock.now - start < .milliseconds(45)
        }
        #expect(shortened)
    }
}
#endif
