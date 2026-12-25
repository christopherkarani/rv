#if os(macOS) || os(Linux)
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Synchronization

/// Copies a runtime's output to the local terminal on its own thread.
///
/// The session loop only reads the host's stream and hands bytes here, so a
/// terminal that is slow to take a burst (a full-screen redraw, a quit
/// screen) or a first screen held back for rv's Ready line never stops the
/// reading. Before this, the loop wrote each frame itself: while a write
/// blocked, the stream's 64 KB queue filled and the window was dropped as
/// "fell behind".
///
/// Output waits here in order, up to `limit` bytes. Past that the window
/// really is behind, and `send` says so.
final class TerminalOutputPump: Sendable {
    enum Sent: Sendable, Equatable {
        case queued
        /// More than `limit` bytes are waiting for the terminal.
        case full
        /// An earlier write failed (the reader left: `| head -1`).
        case closed
    }

    /// Output waiting for the terminal, before the window counts as behind.
    static let defaultLimit = 8 << 20
    /// The most the writer takes in one write, so a long wait never holds
    /// the whole queue out of the count.
    static let batchBytes = 1 << 20

    private struct State {
        var queued: [Data] = []
        var bytes = 0
        var paused = false
        var failure: WorkspaceTerminalSession.OutputWrite?
        var finishing = false
    }

    private let state = Mutex(State())
    private let wake = DispatchSemaphore(value: 0)
    private let finished = DispatchSemaphore(value: 0)
    private let fd: Int32
    private let limit: Int

    init(fd: Int32, limit: Int = TerminalOutputPump.defaultLimit) {
        self.fd = fd
        self.limit = limit
        let thread = Thread { [self] in self.drain() }
        thread.name = "rv terminal output"
        thread.start()
    }

    /// Queues `data` behind what is already waiting.
    func send(_ data: Data) -> Sent {
        guard data.isEmpty == false else { return .queued }
        let sent: Sent = state.withLock { state in
            if state.failure != nil { return .closed }
            guard state.bytes + data.count <= limit else { return .full }
            state.queued.append(data)
            state.bytes += data.count
            return .queued
        }
        if sent == .queued { wake.signal() }
        return sent
    }

    /// Output keeps queueing but none reaches the terminal until `resume`.
    func pause() {
        state.withLock { $0.paused = true }
    }

    func resume() {
        state.withLock { $0.paused = false }
        wake.signal()
    }

    /// Bytes waiting for the terminal.
    var waiting: Int { state.withLock { $0.bytes } }

    /// Writes everything still queued (a pause ends), then stops the
    /// writer. Returns how the writing went. Call once.
    @discardableResult
    func finish() -> WorkspaceTerminalSession.OutputWrite {
        state.withLock { state in
            state.finishing = true
            state.paused = false
        }
        wake.signal()
        finished.wait()
        return state.withLock { $0.failure ?? .written }
    }

    private func drain() {
        while true {
            wake.wait()
            while let batch = take() {
                let wrote = WorkspaceTerminalSession.writeOutput(batch, to: fd)
                if wrote != .written {
                    state.withLock { state in
                        state.failure = wrote
                        state.queued = []
                        state.bytes = 0
                    }
                }
            }
            let done = state.withLock { state in
                state.finishing && (state.queued.isEmpty || state.failure != nil)
            }
            if done {
                finished.signal()
                return
            }
        }
    }

    /// The next run of queued output, at most `batchBytes` (one chunk may
    /// be larger), or nil when paused, failed or empty.
    private func take() -> Data? {
        state.withLock { state in
            guard state.paused == false, state.failure == nil, state.queued.isEmpty == false else { return nil }
            var batch = Data()
            var taken = 0
            for chunk in state.queued {
                guard batch.isEmpty || batch.count + chunk.count <= Self.batchBytes else { break }
                batch.append(chunk)
                taken += 1
            }
            state.queued.removeFirst(taken)
            state.bytes -= batch.count
            return batch
        }
    }
}
#endif
