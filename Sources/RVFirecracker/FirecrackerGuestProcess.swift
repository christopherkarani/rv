#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Dispatch
import Foundation
import RVBoxHost
import Synchronization

/// One command in a Linux box, on a connection of its own.
///
/// A thread reads what the guest sends and hands it to the sinks; a sink
/// that blocks stops the reading, and the guest's command waits with it.
/// Writes go through one queue, so frames never mix and no write runs on a
/// task's thread. Anything the guest sends that makes no sense ends the
/// command: the connection closes, which hangs the command up in the
/// guest, and ``wait()`` throws.
package final class FirecrackerGuestProcess: BoxGuestProcess {
    private struct State {
        var command = GuestCommandState()
        /// Closed once, on the writer queue, after the reader ended.
        var descriptor: Int32?
        /// What its stderr said before it ran: why it did not.
        var preface = Data()
        var startResult: Result<Void, GuestChannelError>?
        var startWaiter: CheckedContinuation<Result<Void, GuestChannelError>, Never>?
        var endResult: Result<Int32, GuestChannelError>?
        var endWaiters: [CheckedContinuation<Result<Int32, GuestChannelError>, Never>] = []
        var stdinWaiter: CheckedContinuation<Void, Never>?
        var pump: Task<Void, Never>?

        /// Checks `frame` against the command's life; the phase it came in.
        mutating func take(_ frame: GuestFrame) -> Result<GuestCommandState.Phase, GuestChannelError> {
            let phase = command.phase
            do throws(GuestChannelError) {
                try command.take(frame)
                return .success(phase)
            } catch {
                return .failure(error)
            }
        }

        mutating func keepPreface(_ bytes: [UInt8]) {
            preface.append(contentsOf: bytes.prefix(max(0, FirecrackerGuestProcess.maxPreface - preface.count)))
        }

        /// The first result counts; who waits for it.
        mutating func started(_ result: Result<Void, GuestChannelError>)
            -> CheckedContinuation<Result<Void, GuestChannelError>, Never>?
        {
            guard startResult == nil else { return nil }
            startResult = result
            defer { startWaiter = nil }
            return startWaiter
        }

        /// The result when it is known, else `waiter` gets it.
        mutating func awaitStart(
            _ waiter: CheckedContinuation<Result<Void, GuestChannelError>, Never>
        ) -> Result<Void, GuestChannelError>? {
            if let startResult { return startResult }
            startWaiter = waiter
            return nil
        }

        mutating func awaitEnd(
            _ waiter: CheckedContinuation<Result<Int32, GuestChannelError>, Never>
        ) -> Result<Int32, GuestChannelError>? {
            if let endResult { return endResult }
            endWaiters.append(waiter)
            return nil
        }

        /// The pump runs from here. True when the command is over already.
        mutating func pumping(_ task: Task<Void, Never>) -> Bool {
            pump = task
            return endResult != nil
        }

        /// How many of `wanted` stdin bytes may go now; nil once the
        /// command is over.
        mutating func room(_ wanted: Int) -> Int? {
            if command.phase == .over || endResult != nil { return nil }
            return command.send(min(wanted, GuestWire.stdinChunk))
        }

        /// False when there is nothing to wait for.
        mutating func awaitRoom(_ waiter: CheckedContinuation<Void, Never>) -> Bool {
            guard endResult == nil, command.outstanding >= GuestWire.stdinWindow else { return false }
            stdinWaiter = waiter
            return true
        }

        mutating func roomMade() -> CheckedContinuation<Void, Never>? {
            defer { stdinWaiter = nil }
            return stdinWaiter
        }

        /// Who waits for the end.
        mutating func ended(
            _ result: Result<Int32, GuestChannelError>
        ) -> [CheckedContinuation<Result<Int32, GuestChannelError>, Never>] {
            endResult = result
            defer { endWaiters = [] }
            return endWaiters
        }

        mutating func releaseDescriptor() -> Int32? {
            defer { descriptor = nil }
            return descriptor
        }
    }

    private static let maxPreface = 4096

    private let request: [UInt8]
    private let terminal: Bool
    private let input: AsyncStream<Data>?
    private let output: (any BoxOutputSink)?
    private let errors: (any BoxOutputSink)?
    private let state: Mutex<State>
    private let writer = DispatchQueue(label: "rv.box.guest-writer")

    /// Connects; the command is asked for by ``start()``.
    package init(
        _ request: GuestRequest, over channel: GuestChannel, input: AsyncStream<Data>? = nil,
        output: (any BoxOutputSink)? = nil, errors: (any BoxOutputSink)? = nil
    ) async throws(GuestChannelError) {
        self.request = try request.encoded()
        terminal = request.terminal
        self.input = input
        self.output = output
        self.errors = errors
        state = Mutex(State(descriptor: try await channel.connect()))
        Thread.detachNewThread { [self] in readLoop() }
    }

    /// Returns once the command runs; throws with the reason when it does not.
    package func start() async throws {
        // A failed send ends the connection, and the reader then says why.
        _ = await send(request)
        let result = await withCheckedContinuation { continuation in
            if let known = state.withLock({ $0.awaitStart(continuation) }) { continuation.resume(returning: known) }
        }
        try result.get()
        let pump = Task { [self] in await sendInput() }
        if state.withLock({ $0.pumping(pump) }) { pump.cancel() }
    }

    /// 128+n when a signal ended it. Throws when the connection ended
    /// first: how the command ended, or whether it did, is then unknown.
    package func wait() async throws -> Int32 {
        let result = await withCheckedContinuation { continuation in
            if let known = state.withLock({ $0.awaitEnd(continuation) }) { continuation.resume(returning: known) }
        }
        return try result.get()
    }

    /// To the command's process group.
    package func signal(_ number: Int32) async throws {
        guard (1...31).contains(number) else { throw GuestChannelError.badRequest("no signal \(number)") }
        guard state.withLock({ $0.command.phase == .running }) else { throw GuestChannelError.lost }
        guard await send(GuestWire.frame("S", [UInt8(number)])) else { throw GuestChannelError.lost }
    }

    package func resize(columns: UInt16, rows: UInt16) async throws {
        guard terminal else { return }
        guard state.withLock({ $0.command.phase == .running }) else { throw GuestChannelError.lost }
        guard await send(GuestWire.frame("W", GuestWire.size(columns: columns, rows: rows))) else {
            throw GuestChannelError.lost
        }
    }

    /// Ends the connection. A command still running is hung up, then killed,
    /// by the guest.
    package func close() async { shutDown() }

    private func shutDown() {
        state.withLock { if let fd = $0.descriptor { HostSocket.shutDown(fd) } }
    }

    // MARK: To the guest

    /// False once the connection is over.
    private func send(_ bytes: [UInt8]) async -> Bool {
        await withCheckedContinuation { continuation in
            writer.async { [self] in
                // Only this queue closes it, so it stays this connection's.
                let descriptor = state.withLock { $0.descriptor }
                guard let descriptor, writeAll(descriptor, bytes) else {
                    shutDown()
                    continuation.resume(returning: false)
                    return
                }
                continuation.resume(returning: true)
            }
        }
    }

    /// Stdin, never more ahead of the command than the guest holds.
    private func sendInput() async {
        guard let input else {
            if terminal == false { _ = await send(GuestWire.frame("C")) }
            return
        }
        for await data in input {
            var rest = data[...]
            while rest.isEmpty == false {
                guard let count = await stdinRoom(rest.count) else { return }
                guard await send(GuestWire.frame("I", Array(rest.prefix(count)))) else { return }
                rest = rest.dropFirst(count)
            }
        }
        // A terminal's end of input is its run going away, and the holder
        // hangs the agent up for that. Only a pipe's end reaches a command.
        if terminal == false, Task.isCancelled == false { _ = await send(GuestWire.frame("C")) }
    }

    /// Waits until some of `wanted` bytes may go; nil once the command is over.
    private func stdinRoom(_ wanted: Int) async -> Int? {
        while let count = state.withLock({ $0.room(wanted) }) {
            if count > 0 { return count }
            await withCheckedContinuation { continuation in
                if state.withLock({ $0.awaitRoom(continuation) }) == false { continuation.resume() }
            }
        }
        return nil
    }

    // MARK: From the guest

    private func readLoop() {
        guard let descriptor = state.withLock({ $0.descriptor }) else { return }
        var decoder = GuestFrameDecoder()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var ending: Result<Int32, GuestChannelError>?
        while ending == nil {
            let count = readSome(descriptor, &buffer)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else {
                ending = .failure(.lost)
                break
            }
            decoder.feed(buffer[0..<count])
            do {
                while ending == nil, let frame = try decoder.next() { ending = try take(frame) }
            } catch {
                ending = .failure(error)
            }
        }
        finish(ending ?? .failure(.lost))
    }

    /// Hands one frame on; its command's end when it was the last.
    private func take(_ frame: GuestFrame) throws(GuestChannelError) -> Result<Int32, GuestChannelError>? {
        let wasRunning = try state.withLock({ $0.take(frame) }).get() == .running
        switch frame {
        case .running:
            started(.success(()))
        case .output(let bytes):
            return write(bytes, to: output)
        case .errors(let bytes):
            if wasRunning { return write(bytes, to: errors) }
            state.withLock { $0.keepPreface(bytes) }
        case .taken:
            state.withLock { $0.roomMade() }?.resume()
        case .ended(let status):
            if wasRunning { return .success(Int32(status)) }
            let why = state.withLock { String(decoding: $0.preface, as: UTF8.self) }
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(.refused(why.isEmpty ? "the command did not start (exit \(status))" : why))
        case .refused(let why):
            return .failure(.refused(String(decoding: why.prefix(Self.maxPreface), as: UTF8.self)))
        }
        return nil
    }

    /// A sink that fails ends the command: its output would be lost, and a
    /// status of 0 would say it was not.
    private func write(
        _ bytes: [UInt8], to sink: (any BoxOutputSink)?
    ) -> Result<Int32, GuestChannelError>? {
        guard let sink, bytes.isEmpty == false else { return nil }
        do {
            try sink.write(Data(bytes))
            return nil
        } catch {
            return .failure(.outputLost)
        }
    }

    private func finish(_ result: Result<Int32, GuestChannelError>) {
        try? output?.close()
        try? errors?.close()
        if case .failure(let error) = result { started(.failure(error)) }
        let waiting = state.withLock { $0.ended(result) }
        state.withLock { $0.pump }?.cancel()
        state.withLock { $0.roomMade() }?.resume()
        waiting.forEach { $0.resume(returning: result) }
        shutDown()
        writer.async { [self] in
            if let fd = state.withLock({ $0.releaseDescriptor() }) { HostSocket.close(fd) }
        }
    }

    private func started(_ result: Result<Void, GuestChannelError>) {
        state.withLock { $0.started(result) }?.resume(returning: result)
    }
}
