#if os(macOS) || os(Linux)
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import RVIsolationCore
import Synchronization

/// How a workspace terminal session ended without a failure.
public enum WorkspaceTerminalOutcome: Sendable, Equatable {
    /// The runtime exited with this status. `timedOutAfter` is the host's
    /// deadline in seconds when that deadline stopped it, else nil.
    case exited(Int32, timedOutAfter: UInt64? = nil)
    /// The local input ended on purpose (Ctrl-D), or a box run stepped
    /// away (Ctrl-] d). The runtime keeps running.
    case inputEnded
}

public enum WorkspaceTerminalSessionFailure: Error, Sendable, Equatable {
    /// The launch closure failed.
    case launch(WorkspaceClientFailure)
    /// The launched runtime has no host-owned terminal.
    case noTerminal
    /// Subscribe, acquire, or the event stream failed.
    case client(WorkspaceClientFailure)
    /// The host dropped this subscriber's backlog.
    case fellBehind
    /// Writing runtime output failed, typically because the local reader
    /// left (`rv workspace run -- yes | head -1`).
    case outputClosed
}

/// The local end of `rv workspace run`: launch, attach to the runtime's
/// terminal, copy its output, and forward input while this client owns it.
public enum WorkspaceTerminalSession {
    /// Always detaches `client` exactly once, after stopping the stdin bridge
    /// and restoring the local terminal. Restore comes first because detach
    /// can block for the describe timeout.
    ///
    /// SIGPIPE is ignored for the whole call, so a closed `output` throws
    /// `.outputClosed` instead of killing the process with the terminal raw.
    /// The disposition is process-wide; the prior one comes back after
    /// detach, last in teardown.
    ///
    /// - Parameters:
    ///   - rows: The row count the runtime was launched with. With
    ///     `columns` it seeds resize tracking, which sends only changes of
    ///     `output`'s window.
    ///   - columns: The column count the runtime was launched with.
    ///   - abandonOnInputEnd: Whether an EOF on owned `input` ends the
    ///     session. Pass true only for an interactive terminal; a pipe or
    ///     /dev/null EOFs at once and must not cut a slow command short.
    ///   - rawMode: Engages raw mode on `input` when this client owns it.
    public static func run(
        client: WorkspaceClient,
        launch: (WorkspaceClient) -> Result<WorkspaceRuntimeReport, WorkspaceClientFailure>,
        rows: Int,
        columns: Int,
        abandonOnInputEnd: Bool,
        input: Int32 = STDIN_FILENO,
        output: Int32 = STDOUT_FILENO,
        rawMode: (Int32) -> LocalTerminalRestorer? = { LocalTerminalRestorer.engage($0) }
    ) throws(WorkspaceTerminalSessionFailure) -> WorkspaceTerminalOutcome {
        var unfiltered: ClaudeResumeHint?
        return try run(
            client: client, launch: launch, rows: rows, columns: columns, abandonOnInputEnd: abandonOnInputEnd,
            input: input, output: output, rawMode: rawMode, resumeHint: &unfiltered)
    }

    /// As above, with the runtime's output passed through `resumeHint`
    /// when it is set: Claude's own resume lines stay off the terminal and
    /// their session id stays in `resumeHint`, also when this throws.
    public static func run(
        client: WorkspaceClient,
        launch: (WorkspaceClient) -> Result<WorkspaceRuntimeReport, WorkspaceClientFailure>,
        rows: Int,
        columns: Int,
        abandonOnInputEnd: Bool,
        input: Int32 = STDIN_FILENO,
        output: Int32 = STDOUT_FILENO,
        rawMode: (Int32) -> LocalTerminalRestorer? = { LocalTerminalRestorer.engage($0) },
        resumeHint: inout ClaudeResumeHint?,
        interrupted: () -> Bool = { false },
        closesOnInterrupt: Bool = false,
        onFirstOutput: (_ wait: (Double) -> Void) -> Void = { _ in },
        onStartNote: ((String) -> Void)? = nil,
        readyAtAgentStart: Bool = false,
        onBoxPage: ((_ port: Int) -> Void)? = nil
    ) throws(WorkspaceTerminalSessionFailure) -> WorkspaceTerminalOutcome {
        var restorer: LocalTerminalRestorer?
        var bridge: TerminalStdinBridge?
        var pump: TerminalOutputPump?
        BrokenPipe.ignore()
        defer {
            // Stopping an unstarted bridge waits out its full timeout, so
            // only a started one is set here. The reader leaves `input`
            // before restore, or a pending read makes restore set PENDIN.
            bridge?.stop()
            // The runtime's last output reaches the terminal before the
            // terminal is put back.
            pump?.finish()
            restorer?.restore()
            _ = client.detach()
            BrokenPipe.restore()
        }
        let runtime: UUID
        switch launch(client) {
        case .failure(let error):
            throw .launch(error)
        case .success(let report):
            guard report.terminal else { throw .noTerminal }
            runtime = report.runtime
        }
        // Ctrl-C while the launch ran: the agent never gets the terminal.
        // It is stopped, and a box this start opened is closed again, so
        // no folder stays mounted with nobody at it. 130 is Ctrl-C's status.
        if interrupted() {
            _ = client.cancelRuntime(runtime)
            if closesOnInterrupt { _ = client.closeWorkspace() }
            return .exited(130, timedOutAfter: nil)
        }
        var firstOutput = true
        // The box helper's lines before the agent draws go to `onStartNote`.
        var notes = BoxStartNotes()
        // A box run that stepped away (Ctrl-] d) stays up for the agent:
        // its marker gives the shell back (``BoxSteppedAway``).
        var steppedAway = onStartNote == nil ? nil : BoxSteppedAway.Scanner()
        // A box port the person said yes to is open (``BoxPageMark``).
        var pages = BoxPageMark.Scanner()
        if case .failure(let error) = client.subscribeTerminal(runtime) {
            throw .client(error)
        }
        let ownsInput: Bool
        switch client.acquireTerminalInput(runtime) {
        case .success:
            ownsInput = true
        case .failure(.terminalUnavailable):
            // The runtime can exit before this client takes input. The exit
            // status is still on the stream.
            ownsInput = false
        case .failure(let error):
            throw .client(error)
        }
        if ownsInput {
            restorer = rawMode(input)
            let reader = TerminalStdinBridge(client: client, runtime: runtime, input: input)
            reader.start()
            bridge = reader
        }
        var window = LocalTerminalWindow(rows: rows, columns: columns)
        let out = TerminalOutputPump(fd: output)
        pump = out
        // The runtime's bytes as the terminal gets them: the box helper's
        // start lines and Claude's resume lines taken out.
        // The box helper said the agent starts: with `readyAtAgentStart`
        // that counts as its first output (a print run draws nothing until
        // it is done). The note is the helper's, never shown.
        var agentStarted = false
        func shown(_ bytes: Data) -> Data {
            var bytes = bytes
            if let onBoxPage { pages.feed(bytes).forEach(onBoxPage) }
            if let onStartNote, notes.passing == false {
                let taken = notes.take(bytes)
                for note in taken.notes {
                    if note == BoxSeatLines.agentStarting { agentStarted = readyAtAgentStart } else { onStartNote(note) }
                }
                bytes = taken.output
            }
            return resumeHint?.pass(bytes) ?? bytes
        }
        func send(_ data: Data) throws(WorkspaceTerminalSessionFailure) {
            switch out.send(data) {
            case .queued: return
            case .full: throw .fellBehind
            case .closed: throw .outputClosed
            }
        }
        // Held output goes out when the runtime pauses or the session ends.
        func drainHint() -> Bool {
            guard let held = resumeHint?.drain(), held.isEmpty == false else { return true }
            return out.send(held) == .queued
        }
        // An exit or failure that came while the first screen was held.
        var ended: Step?
        // `onFirstOutput` waits through this: the stream is still read (a
        // busy agent fills its 64 KB queue in well under a second), and
        // what comes queues behind the paused terminal.
        func holdOutput(_ seconds: Double) {
            guard ended == nil else { return }
            ended = hold(
                seconds: seconds, next: { client.nextTerminalEvent(timeout: $0) },
                runtime: runtime, shown: shown, pump: out)
        }
        while true {
            let inputEnded = bridge?.inputEnded ?? false
            if endsOnInput(ownsInput: ownsInput, abandonOnInputEnd: abandonOnInputEnd, inputEnded: inputEnded) {
                _ = drainHint()
                return .inputEnded
            }
            if let size = LocalTerminalWindow.current(fd: output), size != window {
                window = size
                _ = client.resizeTerminal(runtime, rows: size.rows, columns: size.columns)
            }
            let next = ended ?? step(client.nextTerminalEvent(timeout: 0.2), runtime: runtime)
            switch next {
            case .idle:
                guard drainHint() else { throw .outputClosed }
            case .write(var bytes):
                var away = false
                if var scanner = steppedAway {
                    let scanned = scanner.feed(Array(bytes))
                    steppedAway = scanner
                    bytes = Data(scanned.output)
                    away = scanned.found
                }
                let shownBytes = shown(bytes)
                if away {
                    // The runtime keeps running for the agent; this client leaves.
                    if shownBytes.isEmpty == false { _ = out.send(shownBytes) }
                    let held = notes.flush()
                    if held.isEmpty == false { _ = out.send(held) }
                    _ = drainHint()
                    return .inputEnded
                }
                if firstOutput, shownBytes.isEmpty == false || agentStarted {
                    // The agent's first screen waits behind whatever the
                    // caller draws first (rv's Ready line).
                    firstOutput = false
                    out.pause()
                    try send(shownBytes)
                    onFirstOutput(holdOutput)
                    out.resume()
                    continue
                }
                try send(shownBytes)
            case .exited(let status, let timedOutAfter):
                let held = notes.flush()
                if held.isEmpty == false { _ = out.send(held) }
                _ = drainHint()
                return .exited(status, timedOutAfter: timedOutAfter)
            case .failed(let failure):
                throw failure
            }
        }
    }

    /// Reads the stream for `seconds` while the terminal is paused; what
    /// arrives queues in `pump`. Returns an exit or failure that came
    /// meanwhile, or nil when the time ran out.
    static func hold(
        seconds: Double,
        next: (TimeInterval) -> Result<WorkspaceTerminalRead, WorkspaceClientFailure>,
        runtime: UUID,
        shown: (Data) -> Data,
        pump: TerminalOutputPump
    ) -> Step? {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, seconds) * 1_000_000_000)
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { return nil }
            let read = step(next(min(Double(deadline - now) / 1_000_000_000, 0.05)), runtime: runtime)
            switch read {
            case .idle:
                continue
            case .write(let bytes):
                switch pump.send(shown(bytes)) {
                case .queued: continue
                case .full: return .failed(.fellBehind)
                case .closed: return .failed(.outputClosed)
                }
            case .exited, .failed:
                return read
            }
        }
    }

    /// What one terminal read asks the session loop to do.
    enum Step: Sendable, Equatable {
        case idle
        case write(Data)
        case exited(Int32, timedOutAfter: UInt64? = nil)
        case failed(WorkspaceTerminalSessionFailure)
    }

    static func step(
        _ read: Result<WorkspaceTerminalRead, WorkspaceClientFailure>,
        runtime: UUID
    ) -> Step {
        switch read {
        case .failure(let error):
            return .failed(.client(error))
        case .success(.waiting):
            return .idle
        case .success(.event(let event)):
            guard event.runtime == runtime else { return .idle }
            switch event.body {
            case .replay(_, let bytes), .output(_, let bytes):
                return .write(bytes)
            case .exited(let status, let timedOutAfter):
                return .exited(status, timedOutAfter: timedOutAfter)
            case .overflow:
                return .failed(.fellBehind)
            case .replayBegin, .replayEnd, .inputOwner, .window:
                // Output goes out as a fresh byte stream; there is no retained
                // screen to reconcile with replay bounds or window notices.
                return .idle
            }
        }
    }

    static func endsOnInput(ownsInput: Bool, abandonOnInputEnd: Bool, inputEnded: Bool) -> Bool {
        ownsInput && abandonOnInputEnd && inputEnded
    }

    enum OutputWrite: Sendable, Equatable {
        case written
        case failed(errno: Int32)
    }

    /// Writes all of `data` to `fd`, continuing after short writes and EINTR.
    /// Unlike `FileHandle.write`, a failure is returned rather than raised;
    /// with SIGPIPE ignored, a closed pipe is `.failed(errno: EPIPE)`.
    /// EAGAIN from an inherited `O_NONBLOCK` descriptor waits for room, as a
    /// blocking write would; a gone reader then surfaces as EPIPE.
    static func writeOutput(_ data: Data, to fd: Int32) -> OutputWrite {
        data.withUnsafeBytes { buffer -> OutputWrite in
            guard let base = buffer.baseAddress else { return .written }
            var offset = 0
            while offset < buffer.count {
                let count = Foundation.write(fd, base + offset, buffer.count - offset)
                if count > 0 {
                    offset += count
                } else if count < 0, errno == EINTR {
                    continue
                } else if count < 0, errno == EAGAIN {
                    var ready = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    if poll(&ready, 1, -1) < 0, errno != EINTR { return .failed(errno: errno) }
                } else {
                    return .failed(errno: count < 0 ? errno : EIO)
                }
            }
            return .written
        }
    }

    /// Scopes `SIG_IGN` for SIGPIPE. The disposition is process-wide, so
    /// holders are counted: the first saves the prior action, the last puts
    /// it back. Every `ignore()` needs exactly one `restore()`.
    enum BrokenPipe {
        private struct State {
            var holders = 0
            var previous = sigaction()
        }

        private static let state = Mutex(State())

        static func ignore() {
            state.withLock { state in
                state.holders += 1
                guard state.holders == 1 else { return }
                var action = PlatformCalls.ignoringAction()
                sigaction(SIGPIPE, &action, &state.previous)
            }
        }

        static func restore() {
            state.withLock { state in
                guard state.holders > 0 else { return }
                state.holders -= 1
                guard state.holders == 0 else { return }
                sigaction(SIGPIPE, &state.previous, nil)
            }
        }
    }
}
#endif
