#if os(macOS) || os(Linux)
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Synchronization
import Testing
@testable import RVIsolation

@Suite("Workspace terminal session", .serialized)
struct WorkspaceTerminalSessionTests {
    private static let runtime = UUID()
    private static let foreign = UUID()
    private static let batch = UUID()

    private static func event(
        _ body: WorkspaceTerminalEvent.Body,
        runtime: UUID = runtime
    ) -> Result<WorkspaceTerminalRead, WorkspaceClientFailure> {
        .success(.event(WorkspaceTerminalEvent(runtime: runtime, body: body)))
    }

    struct StepCase: Sendable, CustomTestStringConvertible {
        var name: String
        var read: Result<WorkspaceTerminalRead, WorkspaceClientFailure>
        var expected: WorkspaceTerminalSession.Step
        var testDescription: String { name }
    }

    static let stepCases: [StepCase] = [
        StepCase(name: "wait expired", read: .success(.waiting), expected: .idle),
        StepCase(
            name: "foreign output",
            read: event(.output(sequence: 1, bytes: Data("x".utf8)), runtime: foreign),
            expected: .idle
        ),
        StepCase(name: "foreign exit", read: event(.exited(4), runtime: foreign), expected: .idle),
        StepCase(name: "foreign overflow", read: event(.overflow, runtime: foreign), expected: .idle),
        StepCase(
            name: "replay bytes",
            read: event(.replay(sequence: 1, bytes: Data("old".utf8))),
            expected: .write(Data("old".utf8))
        ),
        StepCase(
            name: "output bytes",
            read: event(.output(sequence: 2, bytes: Data("new".utf8))),
            expected: .write(Data("new".utf8))
        ),
        StepCase(
            name: "replay begin",
            read: event(.replayBegin(batch: batch, truncated: true, byteCount: 3)),
            expected: .idle
        ),
        StepCase(name: "replay end", read: event(.replayEnd(batch: batch)), expected: .idle),
        StepCase(name: "input owner", read: event(.inputOwner(false)), expected: .idle),
        StepCase(name: "window notice", read: event(.window(rows: 30, columns: 100)), expected: .idle),
        StepCase(name: "exit status", read: event(.exited(7)), expected: .exited(7)),
        StepCase(name: "killed exit", read: event(.exited(9)), expected: .exited(9, timedOutAfter: nil)),
        StepCase(
            name: "timed-out exit",
            read: event(.exited(9, timedOutAfter: 30)),
            expected: .exited(9, timedOutAfter: 30)
        ),
        StepCase(name: "overflow", read: event(.overflow), expected: .failed(.fellBehind)),
        StepCase(name: "workspace closed", read: .failure(.workspaceClosed), expected: .failed(.client(.workspaceClosed))),
        StepCase(name: "disconnect", read: .failure(.disconnected), expected: .failed(.client(.disconnected))),
        StepCase(name: "bad frame", read: .failure(.malformed), expected: .failed(.client(.malformed))),
    ]

    @Test(arguments: stepCases)
    func stepMapsEachTerminalRead(_ row: StepCase) {
        #expect(WorkspaceTerminalSession.step(row.read, runtime: Self.runtime) == row.expected)
    }

    struct InputEndCase: Sendable, CustomTestStringConvertible {
        var ownsInput: Bool
        var abandonOnInputEnd: Bool
        var inputEnded: Bool
        var ends: Bool
        var testDescription: String {
            "owns=\(ownsInput) abandon=\(abandonOnInputEnd) ended=\(inputEnded)"
        }
    }

    /// Only an owned, interactive input that ended abandons the run. A pipe
    /// or /dev/null EOFs at once and must not cut a slow command short.
    static let inputEndCases: [InputEndCase] = [
        InputEndCase(ownsInput: false, abandonOnInputEnd: false, inputEnded: false, ends: false),
        InputEndCase(ownsInput: false, abandonOnInputEnd: false, inputEnded: true, ends: false),
        InputEndCase(ownsInput: false, abandonOnInputEnd: true, inputEnded: false, ends: false),
        InputEndCase(ownsInput: false, abandonOnInputEnd: true, inputEnded: true, ends: false),
        InputEndCase(ownsInput: true, abandonOnInputEnd: false, inputEnded: false, ends: false),
        InputEndCase(ownsInput: true, abandonOnInputEnd: false, inputEnded: true, ends: false),
        InputEndCase(ownsInput: true, abandonOnInputEnd: true, inputEnded: false, ends: false),
        InputEndCase(ownsInput: true, abandonOnInputEnd: true, inputEnded: true, ends: true),
    ]

    @Test(arguments: inputEndCases)
    func endsOnInputOnlyForOwnedInteractiveEOF(_ row: InputEndCase) {
        #expect(
            WorkspaceTerminalSession.endsOnInput(
                ownsInput: row.ownsInput,
                abandonOnInputEnd: row.abandonOnInputEnd,
                inputEnded: row.inputEnded
            ) == row.ends
        )
    }

    /// `stop()` drains through this. A source that never runs dry used to
    /// hold teardown forever; it is not a terminal, so nothing is read.
    @Test func drainSkipsInputThatIsNotATerminal() throws {
        let zero = open("/dev/zero", O_RDONLY)
        try #require(zero >= 0)
        defer { close(zero) }
        #expect(TerminalStdinBridge.drain(zero) == 0)
    }

    @Test func drainDiscardsPendingTerminalInputWithinItsLimit() throws {
        var master: Int32 = -1
        var slave: Int32 = -1
        try #require(openpty(&master, &slave, nil, nil, nil) == 0)
        defer {
            close(master)
            close(slave)
        }
        let line = Array("typed\n".utf8)
        try #require(write(master, line, line.count) == line.count)
        var ready = pollfd(fd: slave, events: Int16(POLLIN), revents: 0)
        try #require(poll(&ready, 1, 1000) == 1)

        #expect(TerminalStdinBridge.drain(slave, limit: 0) == 0)
        #expect(TerminalStdinBridge.drain(slave) == line.count)
        #expect(TerminalStdinBridge.drain(slave) == 0)
    }

    /// A large write to a pipe returns short; the helper keeps going until
    /// every byte is out.
    @Test func writeOutputWritesEveryByteThroughShortWrites() throws {
        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        let payload = Data((0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0) })
        let readEnd = ends[0]
        let received = Mutex(Data())
        let reader = Thread {
            var chunk = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let count = read(readEnd, &chunk, chunk.count)
                if count <= 0 { break }
                received.withLock { $0.append(contentsOf: chunk[0..<count]) }
            }
        }
        reader.start()

        let result = WorkspaceTerminalSession.writeOutput(payload, to: ends[1])
        close(ends[1])

        #expect(result == .written)
        let drained = waitUntil(seconds: 5) { received.withLock { $0.count } == payload.count }
        #expect(drained)
        #expect(received.withLock { $0 } == payload)
        close(readEnd)
    }

    /// `rv workspace run -- yes | head -1`: the reader is gone. The write
    /// reports EPIPE instead of raising. The descriptor opts out of SIGPIPE
    /// here so this test leaves the process-wide disposition alone.
    @Test func writeOutputReportsAClosedPipeInsteadOfRaising() throws {
        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        defer { close(ends[1]) }
        close(ends[0])
        try Self.reportBrokenPipe(ends[1])
        defer { Self.endReportingBrokenPipe() }

        #expect(
            WorkspaceTerminalSession.writeOutput(Data("y\n".utf8), to: ends[1]) == .failed(errno: EPIPE)
        )
    }

    @Test func writeOutputReportsOtherWriteErrors() {
        #expect(WorkspaceTerminalSession.writeOutput(Data("y".utf8), to: -1) == .failed(errno: EBADF))
    }

    @Test func writeOutputOfNothingSucceeds() {
        #expect(WorkspaceTerminalSession.writeOutput(Data(), to: -1) == .written)
    }

    /// Inherited O_NONBLOCK on stdout makes a full pipe or terminal return
    /// EAGAIN. That is back-pressure, not a closed reader: the helper waits
    /// for room and finishes the write.
    @Test func writeOutputWaitsOutANonBlockingFullPipe() throws {
        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        try #require(fcntl(ends[1], F_SETFL, fcntl(ends[1], F_GETFL) | O_NONBLOCK) == 0)
        let payload = Data((0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0) })
        let readEnd = ends[0]
        let received = Mutex(Data())
        let reader = Thread {
            var chunk = [UInt8](repeating: 0, count: 4 * 1024)
            while true {
                let count = read(readEnd, &chunk, chunk.count)
                if count <= 0 { break }
                received.withLock { $0.append(contentsOf: chunk[0..<count]) }
                usleep(100)
            }
        }
        reader.start()

        let result = WorkspaceTerminalSession.writeOutput(payload, to: ends[1])
        close(ends[1])

        #expect(result == .written)
        let drained = waitUntil(seconds: 10) { received.withLock { $0.count } == payload.count }
        #expect(drained)
        #expect(received.withLock { $0 } == payload)
        close(readEnd)
    }

    /// What the session does: while SIGPIPE is ignored, a closed pipe is an
    /// EPIPE the process survives. The disposition is process-wide, so this
    /// is the only test in this bundle that changes it. It installs its own
    /// SA_SIGINFO handler first, so the check does not depend on what the
    /// runner inherited, and puts the inherited action back at the end.
    /// Overlapping holders keep SIGPIPE ignored until the last restore puts
    /// back the whole action the first saved; an unmatched restore is inert.
    @Test func brokenPipeIgnoreIsScopedAndRestoresThePriorDisposition() throws {
        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        defer { close(ends[1]) }
        close(ends[0])
        var inherited = sigaction()
        try #require(sigaction(SIGPIPE, nil, &inherited) == 0)
        defer { sigaction(SIGPIPE, &inherited, nil) }
        var installed = sigaction()
        #if canImport(Darwin)
        installed.__sigaction_u.__sa_sigaction = { _, _, _ in }
        #else
        installed.__sigaction_handler.sa_sigaction = { _, _, _ in }
        #endif
        sigemptyset(&installed.sa_mask)
        sigaddset(&installed.sa_mask, SIGUSR2)
        installed.sa_flags = SA_SIGINFO | SA_RESTART
        try #require(sigaction(SIGPIPE, &installed, nil) == 0)
        let before = Self.pipeAction()

        WorkspaceTerminalSession.BrokenPipe.restore()
        #expect(Self.pipeAction() == before)

        WorkspaceTerminalSession.BrokenPipe.ignore()
        #expect(Self.pipeAction().handler == Self.ignoredHandler)
        #expect(
            WorkspaceTerminalSession.writeOutput(Data("y\n".utf8), to: ends[1]) == .failed(errno: EPIPE)
        )
        WorkspaceTerminalSession.BrokenPipe.ignore()
        WorkspaceTerminalSession.BrokenPipe.restore()
        #expect(Self.pipeAction().handler == Self.ignoredHandler)
        WorkspaceTerminalSession.BrokenPipe.restore()

        #expect(Self.pipeAction() == before)
        #expect(before.handler != Self.ignoredHandler)
        #expect(before.flags == SA_SIGINFO | SA_RESTART)
    }

    private struct PipeAction: Equatable {
        var handler: Int
        /// The signals held back while the handler runs.
        var mask: [Int32]
        var flags: Int32
    }

    private static let ignoredHandler = unsafeBitCast(SIG_IGN, to: Int.self)

    private static func pipeAction() -> PipeAction {
        var current = sigaction()
        sigaction(SIGPIPE, nil, &current)
        #if canImport(Darwin)
        let handler = unsafeBitCast(current.__sigaction_u.__sa_handler, to: Int.self)
        let flags = current.sa_flags
        #else
        let handler = unsafeBitCast(current.__sigaction_handler.sa_handler, to: Int.self)
        // The C library's own flag (SA_RESTORER) is not the caller's.
        let flags = current.sa_flags & ~0x0400_0000
        #endif
        return PipeAction(
            handler: handler,
            mask: (1..<32).filter { sigismember(&current.sa_mask, $0) == 1 },
            flags: flags
        )
    }

    /// Writes to `pipe` report EPIPE instead of raising SIGPIPE, until
    /// `endReportingBrokenPipe`. The Mac says so for one descriptor. Linux
    /// can only say it for the process, which is why this suite is serial.
    private static func reportBrokenPipe(_ pipe: Int32) throws {
        #if canImport(Darwin)
        try #require(fcntl(pipe, F_SETNOSIGPIPE, 1) == 0)
        #else
        WorkspaceTerminalSession.BrokenPipe.ignore()
        #endif
    }

    private static func endReportingBrokenPipe() {
        #if os(Linux)
        WorkspaceTerminalSession.BrokenPipe.restore()
        #endif
    }

    // MARK: Held first screen and the output pump

    /// Everything written to a pipe, read on a thread of its own.
    private final class Collected: Sendable {
        private let data = Mutex(Data())

        init(_ fd: Int32) {
            Thread { [self] in
                var chunk = [UInt8](repeating: 0, count: 16 * 1024)
                while true {
                    let count = read(fd, &chunk, chunk.count)
                    if count <= 0 { break }
                    self.data.withLock { $0.append(contentsOf: chunk[0..<count]) }
                }
            }.start()
        }

        func withLock<T>(_ body: (Data) -> T) -> T { data.withLock { body($0) } }
    }

    private static func collect(_ fd: Int32) -> Collected { Collected(fd) }

    /// `rv pi` drew its first screen at ~150 KB/s while rv showed Ready.
    /// The session used to sleep through that pause, the 64 KB stream
    /// queue filled and the window was dropped as "fell behind". Now the
    /// hold keeps reading: 800 KB arrive, nothing is lost, nothing reaches
    /// the terminal until the pause ends, and then all of it in order.
    @Test func holdKeepsReadingPastTheStreamQueueAndReleasesInOrder() throws {
        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        let received = Self.collect(ends[0])
        let pump = TerminalOutputPump(fd: ends[1])
        pump.pause()
        let chunks = (0..<200).map { index in Data(repeating: UInt8(index % 251), count: 4_096) }
        var reads = chunks.enumerated().map { index, bytes in
            Self.event(.output(sequence: Int64(index + 1), bytes: bytes))
        }
        let ended = WorkspaceTerminalSession.hold(
            seconds: 0.3,
            next: { _ in
                guard reads.isEmpty == false else {
                    usleep(5_000)
                    return .success(.waiting)
                }
                return reads.removeFirst()
            },
            runtime: Self.runtime, shown: { $0 }, pump: pump)

        #expect(ended == nil)
        #expect(reads.isEmpty)
        #expect(pump.waiting == 200 * 4_096)
        #expect(received.withLock { $0.isEmpty })
        pump.resume()
        #expect(pump.finish() == .written)
        close(ends[1])
        #expect(waitUntil(seconds: 5) { received.withLock { $0.count } == 200 * 4_096 })
        #expect(received.withLock { $0 } == chunks.reduce(Data(), +))
        close(ends[0])
    }

    /// An agent that quits while Ready shows: the exit ends the hold and
    /// goes back to the session, after its last bytes.
    @Test func holdReturnsAnExitThatCameMeanwhile() throws {
        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        let received = Self.collect(ends[0])
        let pump = TerminalOutputPump(fd: ends[1])
        pump.pause()
        var reads = [
            Self.event(.output(sequence: 1, bytes: Data("bye".utf8))),
            Self.event(.exited(3)),
            Self.event(.output(sequence: 2, bytes: Data("never".utf8))),
        ]
        let ended = WorkspaceTerminalSession.hold(
            seconds: 5, next: { _ in reads.removeFirst() }, runtime: Self.runtime, shown: { $0 }, pump: pump)
        #expect(ended == .exited(3))
        #expect(reads.count == 1)
        #expect(pump.finish() == .written)
        close(ends[1])
        #expect(waitUntil(seconds: 5) { received.withLock { $0 } == Data("bye".utf8) })
        close(ends[0])
    }

    /// The hold passes bytes through the same filter as the session (start
    /// notes, Claude's resume lines) and stops at the stream's own
    /// overflow notice.
    @Test func holdFiltersAndStopsAtAnOverflowNotice() throws {
        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        let received = Self.collect(ends[0])
        let pump = TerminalOutputPump(fd: ends[1])
        var reads = [
            Self.event(.output(sequence: 1, bytes: Data("abc".utf8))),
            Self.event(.overflow),
        ]
        let ended = WorkspaceTerminalSession.hold(
            seconds: 5, next: { _ in reads.removeFirst() }, runtime: Self.runtime,
            shown: { Data($0.reversed()) }, pump: pump)
        #expect(ended == .failed(.fellBehind))
        #expect(pump.finish() == .written)
        close(ends[1])
        #expect(waitUntil(seconds: 5) { received.withLock { $0 } == Data("cba".utf8) })
        close(ends[0])
    }

    /// Past its limit the pump says the window is behind instead of
    /// growing without bound.
    @Test func pumpSaysFullPastItsLimit() throws {
        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        let received = Self.collect(ends[0])
        let pump = TerminalOutputPump(fd: ends[1], limit: 10)
        pump.pause()
        #expect(pump.send(Data(repeating: 1, count: 8)) == .queued)
        #expect(pump.send(Data(repeating: 2, count: 8)) == .full)
        #expect(pump.send(Data()) == .queued)
        #expect(pump.finish() == .written)
        close(ends[1])
        #expect(waitUntil(seconds: 5) { received.withLock { $0 } == Data(repeating: 1, count: 8) })
        close(ends[0])
    }

    /// `rv workspace run -- yes | head -1`: once a write fails, the next
    /// send says the output is closed.
    @Test func pumpReportsAClosedReader() throws {
        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        close(ends[0])
        try Self.reportBrokenPipe(ends[1])
        defer { Self.endReportingBrokenPipe() }
        let pump = TerminalOutputPump(fd: ends[1])
        #expect(pump.send(Data("y\n".utf8)) == .queued)
        #expect(waitUntil(seconds: 5) { pump.send(Data("y".utf8)) == .closed })
        #expect(pump.finish() == .failed(errno: EPIPE))
        close(ends[1])
    }

    private func waitUntil(seconds: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            usleep(10_000)
        }
        return condition()
    }
}
#endif
