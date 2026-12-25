import Foundation
import RVMicroVMCore
import Synchronization

/// What a joining session took beyond the project tree.
struct Seat {
    /// Its worktree, seat name and branch; nil in the shared tree.
    var worktree: (directory: String, name: String, branch: String)?
    var home: String?
    var lane: BoxOpenLane?
    /// The launch's staged home files, which its agent may read until it ends.
    var homeStage: String?
}

/// One agent's guest command and where its output goes.
final class BoxSession: Sendable {
    let id: Int
    let terminal: Bool
    let input: AsyncStream<Data>
    private let startedAt = ContinuousClock.now
    private let command: [String]
    /// The agent's output counts as the box being busy (``BoxRest``).
    private let activity: BoxActivity?
    private let inputContinuation: AsyncStream<Data>.Continuation

    private struct State {
        var connection: BoxConnection?
        var backlog = BoxOutputBacklog()
        var process: (any BoxGuestProcess)?
        var size: (columns: UInt16, rows: UInt16)?
        /// The agent's terminal modes as its output sets them, and as they
        /// were when its run stepped away (the run turned them off then).
        var modes = BoxTerminalModes()
        var modesAtDetach: BoxTerminalModes?
        /// Runs that stepped away from this session and stay up for it.
        var parked: [BoxConnection] = []
        /// When its terminal last sent something.
        var typedAt: ContinuousClock.Instant?
        /// Its run can put a port question to the person.
        var asksPorts = false
        /// The detach keys came before the guest command was up.
        var detachAsked = false
    }

    private let state = Mutex(State())

    init(id: Int, terminal: Bool, command: [String], activity: BoxActivity? = nil) {
        self.id = id
        self.terminal = terminal
        self.command = command
        self.activity = activity
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .unbounded)
        input = stream
        inputContinuation = continuation
    }

    var process: (any BoxGuestProcess)? { state.withLock { $0.process } }

    var detachAsked: Bool { state.withLock { $0.detachAsked } }
    func askDetach() { state.withLock { $0.detachAsked = true } }

    /// Quiet, it waits on the person at its terminal (``BoxRest``).
    var waitsForPerson: Bool {
        BoxRest.waitsForPerson(terminal: terminal, typed: state.withLock { $0.typedAt != nil }, command: command)
    }

    /// Guest output: to the attached run, else into the backlog. Sent
    /// under the lock, so a reattach's backlog always precedes new output.
    func emit(_ data: Data, stderr: Bool) {
        activity?.touch()
        state.withLock { state in
            if terminal, stderr == false { state.modes.feed(Array(data)) }
            guard let connection = state.connection else {
                state.backlog.append(Array(data))
                return
            }
            for frame in BoxAttachFrame.chunked(Array(data), stderr ? BoxAttachFrame.stderr : BoxAttachFrame.stdout) {
                guard connection.send(frame) else { break }
            }
        }
    }

    func attach(_ connection: BoxConnection, asksPorts: Bool) {
        state.withLock { state in
            state.connection = connection
            state.asksPorts = asksPorts
            // Coming back: the agent's modes as it left them, before
            // what it drew meanwhile and its repaint.
            let restoring = state.modesAtDetach.map(\.restoring) ?? []
            state.modesAtDetach = nil
            let replay = restoring + state.backlog.drain()
            for frame in BoxAttachFrame.chunked(replay, BoxAttachFrame.stdout) {
                guard connection.send(frame) else { break }
            }
        }
    }

    func detach() {
        state.withLock { state in
            state.connection = nil
            state.modesAtDetach = state.modes
        }
    }

    /// One line to the attached run, if any.
    func note(_ line: String) {
        state.withLock { $0.connection }?.note(line)
    }

    /// When the person last typed at its terminal, for a running agent whose
    /// attached run can ask them something; nil for any other.
    var canAskSince: ContinuousClock.Instant? {
        state.withLock { state in
            guard terminal, state.asksPorts, state.connection != nil, state.process != nil else { return nil }
            return state.typedAt ?? startedAt
        }
    }

    func askPort(_ port: UInt16) -> Bool {
        state.withLock { $0.connection }?.send(.askPort(port)) ?? false
    }

    func yieldInput(_ data: Data) {
        state.withLock { $0.typedAt = .now }
        inputContinuation.yield(data)
    }

    func finishInput() { inputContinuation.finish() }

    func started(_ process: any BoxGuestProcess) async {
        let size = state.withLock { state -> (columns: UInt16, rows: UInt16)? in
            state.process = process
            return state.size
        }
        if terminal, let size {
            try? await process.resize(columns: size.columns, rows: size.rows)
        }
    }

    func resize(columns: UInt16, rows: UInt16) async {
        let process = state.withLock { state -> (any BoxGuestProcess)? in
            state.size = (columns, rows)
            return state.process
        }
        guard terminal, let process, columns > 0, rows > 0 else { return }
        try? await process.resize(columns: columns, rows: rows)
    }

    /// What a full-screen agent had on its screen is gone after a question:
    /// it draws again. Any other's screen came back by itself.
    func redrawAfterQuestion() async {
        if state.withLock({ $0.modes.alternate }) { await redraw() }
    }

    /// A reattached TUI repaints on SIGWINCH, which only a size change
    /// sends: step one row down and back.
    func redraw() async {
        let (process, size) = state.withLock { ($0.process, $0.size) }
        guard terminal, let process, let size, size.rows > 1, size.columns > 0 else { return }
        try? await process.resize(columns: size.columns, rows: size.rows - 1)
        try? await process.resize(columns: size.columns, rows: size.rows)
    }

    func finish(status: Int32) {
        let connections = state.withLock { state -> [BoxConnection] in
            defer {
                state.connection = nil
                state.parked = []
            }
            return (state.connection.map { [$0] } ?? []) + state.parked
        }
        inputContinuation.finish()
        for connection in connections {
            _ = connection.send(.exit(status))
            connection.shutdown()
        }
    }

    func park(_ connection: BoxConnection) {
        state.withLock { $0.parked.append(connection) }
    }

    /// False when `connection` was not one of this session's parked runs.
    func unpark(_ connection: BoxConnection) -> Bool {
        state.withLock { state in
            let before = state.parked.count
            state.parked.removeAll { $0 === connection }
            return state.parked.count != before
        }
    }

    var isParked: Bool { state.withLock { $0.parked.isEmpty == false } }
}

struct BoxSessionOutput: BoxOutputSink {
    let session: BoxSession
    let stderr: Bool
    func write(_ data: Data) throws { session.emit(data, stderr: stderr) }
    func close() throws {}
}
