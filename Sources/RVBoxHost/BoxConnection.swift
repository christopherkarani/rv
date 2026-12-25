#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation
import RVMicroVMCore
import Synchronization

/// One `rv-microvm run` on the holder's socket.
///
/// Sending never blocks: frames go into a bounded ``BoxOutboundQueue`` and
/// this connection's own writer thread writes them, so a run that stops
/// reading stalls only that thread, never a session's lock or the holder.
/// One that falls ``BoxOutboundQueue/defaultLimit`` behind is dropped (its
/// socket shut down, as if it went away). The descriptor is closed once
/// both the reader and the writer are done with it.
final class BoxConnection: Sendable {
    private let fd: Int32

    private struct Outbound {
        var queue = BoxOutboundQueue()
        /// Takes no more frames: the connection is ending.
        var closing = false
        var shutDown = false
        /// Reader and writer each end once; the second closes `fd`.
        var ended = 0
    }

    private let outbound = Mutex(Outbound())
    private let wake = DispatchSemaphore(value: 0)

    private struct State {
        var session: BoxSession?
        var pendingInput: [Data] = []
        var inputClosed = false
        var size: (columns: UInt16, rows: UInt16)?
        var unbound = false
        /// The box's browser, when this is a person watching it.
        var browser: BoxBrowserGuest?
    }

    private let state = Mutex(State())
    private let proceeded = OneShot()

    init(fd: Int32) {
        self.fd = fd
        SocketBridge.suppressSigpipe(fd)
        Thread.detachNewThread { [self] in self.writeLoop() }
    }

    /// False once the run is gone, ending, or dropped for falling behind.
    @discardableResult
    func send(_ frame: BoxAttachFrame) -> Bool {
        let (accepted, overflowed) = outbound.withLock { outbound -> (Bool, Bool) in
            guard !outbound.closing else { return (false, false) }
            if outbound.queue.push(frame.encoded) { return (true, false) }
            return (false, true)
        }
        if overflowed { abort() }
        if accepted { wake.signal() }
        return accepted
    }

    func note(_ line: String) { _ = send(.note(Array(line.utf8))) }

    func refuse(_ line: String) {
        // Also into holder.log (this holder's stderr), with the time: the
        // run's own copy of the reason reaches no screen when rv's host
        // gives up first (21 Dec 2026).
        report("\(ISO8601DateFormatter().string(from: Date())) refused a start: \(line)")
        _ = send(.refused(Array(line.utf8)))
        shutdown()
    }

    /// Stdin and size frames go to `session` from now on, in arrival order.
    func bind(_ session: BoxSession) async {
        let size = state.withLock { state -> (columns: UInt16, rows: UInt16)? in
            guard !state.unbound else { return nil }
            state.session = session
            for chunk in state.pendingInput { session.yieldInput(chunk) }
            state.pendingInput = []
            if state.inputClosed, !session.terminal { session.finishInput() }
            return state.size
        }
        if let size { await session.resize(columns: size.columns, rows: size.rows) }
    }

    /// Stdin goes to the box's browser from now on, in arrival order.
    func bind(browser: BoxBrowserGuest) {
        state.withLock { state in
            for chunk in state.pendingInput { browser.hear(chunk, from: self) }
            state.pendingInput = []
            state.browser = browser
        }
    }

    /// After a detach: this run's input no longer reaches the session.
    func unbind() {
        state.withLock { state in
            state.session = nil
            state.unbound = true
        }
    }

    func deliverInput(_ data: Data) {
        state.withLock { state in
            if let browser = state.browser {
                browser.hear(data, from: self)
            } else if let session = state.session {
                session.yieldInput(data)
            } else if !state.unbound {
                state.pendingInput.append(data)
            }
        }
    }

    func deliverInputClosed() {
        state.withLock { state in
            state.inputClosed = true
            // A terminal's end of input is the run going away, handled by
            // connectionClosed; only a pipe's EOF reaches the guest.
            if let session = state.session, !session.terminal { session.finishInput() }
        }
    }

    func resize(columns: UInt16, rows: UInt16) {
        let session = state.withLock { state -> BoxSession? in
            state.size = (columns, rows)
            return state.session
        }
        if let session { Task { await session.resize(columns: columns, rows: rows) } }
    }

    func proceed() { proceeded.signal(true) }

    func waitProceed() async -> Bool { await proceeded.wait() }

    /// Ends both directions once what is queued is written (five seconds
    /// at most); the reader then sees EOF and closes.
    func shutdown() {
        outbound.withLock { $0.closing = true }
        wake.signal()
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [self] in abort() }
    }

    /// Ends both directions now; what is queued is dropped.
    private func abort() {
        outbound.withLock { outbound in
            outbound.closing = true
            outbound.queue = BoxOutboundQueue()
            // `ended == 2`: the descriptor is closed, maybe reused already.
            guard !outbound.shutDown, outbound.ended < 2 else { return }
            outbound.shutDown = true
            HostSocket.shutDown(fd)
        }
        wake.signal()
    }

    /// Called once by the reader after EOF.
    func close() {
        proceeded.signal(false)
        abort()
        endSide()
    }

    private func endSide() {
        outbound.withLock { outbound in
            outbound.ended += 1
            if outbound.ended == 2 { HostSocket.close(fd) }
        }
    }

    /// Writes queued frames, outside every lock, until the connection
    /// ends; then shuts the socket down (the reader sees EOF) and ends.
    private func writeLoop() {
        while true {
            wake.wait()
            let batch = outbound.withLock { $0.queue.takeAll() }
            for frame in batch where !writeAll(fd, frame) {
                abort()
                break
            }
            let done = outbound.withLock { outbound -> Bool in
                guard outbound.closing, outbound.queue.isEmpty else { return false }
                if !outbound.shutDown {
                    outbound.shutDown = true
                    HostSocket.shutDown(fd)
                }
                return true
            }
            if done {
                endSide()
                return
            }
        }
    }

    /// Reads frames until EOF and hands them to `holder`. Runs on its own
    /// thread for the connection's lifetime.
    func readLoop(holder: BoxHolder) {
        var decoder = BoxAttachFrame.Decoder()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var requested = false
        reading: while true {
            let count = readSome(fd, &buffer)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            decoder.feed(Array(buffer[0..<count]))
            while true {
                guard case .success(let decoded) = decoder.next() else { break reading }
                guard let frame = decoded else { break }
                switch frame {
                case .request(let bytes):
                    guard !requested,
                        let request = try? JSONDecoder().decode(BoxAttachRequest.self, from: Data(bytes))
                    else { break reading }
                    requested = true
                    // rv term's reads (turns) never count as the person
                    // being back; an agent starting or joining does.
                    if request.schema != BoxAttachRequest.turnSchema { holder.activity.touch() }
                    Task { await holder.admit(request, from: self) }
                case .stdin(let bytes):
                    // The first key wakes a resting box (``BoxActivity``).
                    holder.activity.touch()
                    deliverInput(Data(bytes))
                case .stdinClosed:
                    holder.activity.touch()
                    deliverInputClosed()
                case .resize(let columns, let rows):
                    holder.activity.touch()
                    resize(columns: columns, rows: rows)
                case .signal(let number):
                    holder.activity.touch()
                    Task { await holder.signal(number, from: self) }
                case .detach:
                    Task { await holder.detach(self) }
                case .proceed:
                    proceed()
                default:
                    break reading
                }
            }
        }
        close()
        Task { await holder.connectionClosed(self) }
    }
}
