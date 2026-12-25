#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVMicroVMCore
import Synchronization

/// Where a guest process's output goes, chunk by chunk.
package protocol BoxOutputSink: Sendable {
    func write(_ data: Data) throws
    /// The guest will write no more.
    func close() throws
}

/// Collects the guest relay's stdout and reports when it printed `ready`.
package final class ReadyLatch: BoxOutputSink {
    private struct State {
        var buffer = Data()
        var ready = false
        var waiters: [CheckedContinuation<Bool, Never>] = []
    }

    private let state = Mutex(State())
    private static let marker = Data("ready\n".utf8)

    package init() {}

    package func write(_ data: Data) throws {
        let resumed: [CheckedContinuation<Bool, Never>] = state.withLock { state in
            guard state.ready == false else { return [] }
            state.buffer.append(data)
            guard state.buffer.range(of: Self.marker) != nil else {
                if state.buffer.count > 4096 { state.buffer.removeFirst(state.buffer.count - 4096) }
                return []
            }
            state.ready = true
            let waiters = state.waiters
            state.waiters = []
            return waiters
        }
        resumed.forEach { $0.resume(returning: true) }
    }

    package func close() throws {
        fail()
    }

    /// Wakes waiters with `false`: the relay exited or timed out.
    package func fail() {
        let resumed: [CheckedContinuation<Bool, Never>] = state.withLock { state in
            let waiters = state.waiters
            state.waiters = []
            return waiters
        }
        resumed.forEach { $0.resume(returning: false) }
    }

    package func wait() async -> Bool {
        await withCheckedContinuation { continuation in
            let readyNow: Bool? = state.withLock { state in
                if state.ready { return true }
                state.waiters.append(continuation)
                return nil
            }
            if let readyNow { continuation.resume(returning: readyNow) }
        }
    }

    /// How long a guest relay may take to listen.
    package static let limit: Duration = .seconds(20)

    /// ``wait()``, false after ``limit``.
    package func waitWithinLimit() async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { await self.wait() }
            group.addTask {
                try? await Task.sleep(for: Self.limit)
                self.fail()
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }
}

/// Bounded copy of guest stderr, shown only when setup fails.
package final class CapturedOutput: BoxOutputSink {
    private let data = Mutex(Data())

    package init() {}

    package func write(_ chunk: Data) throws {
        data.withLock { buffer in
            buffer.append(chunk)
            if buffer.count > 16_384 { buffer.removeFirst(buffer.count - 16_384) }
        }
    }

    package func close() throws {}

    package var text: String {
        data.withLock { String(decoding: $0, as: UTF8.self) }
    }
}

/// Guest output into a host file; remembers a failed write.
final class FileSink: BoxOutputSink {
    private struct State {
        var fd: Int32
        var failed = false
    }

    private let state: Mutex<State>

    init(fd: Int32) {
        state = Mutex(State(fd: fd))
    }

    func write(_ data: Data) throws {
        state.withLock { state in
            guard state.fd >= 0, !state.failed else { return }
            if !writeAll(state.fd, Array(data)) { state.failed = true }
        }
    }

    func close() throws {}

    /// Flushes and closes the file; false when any write failed.
    func finish() -> Bool {
        state.withLock { state in
            guard state.fd >= 0 else { return false }
            let synced = fsync(state.fd) == 0
            let closed = HostSocket.close(state.fd) == 0
            state.fd = -1
            return synced && closed && !state.failed
        }
    }
}
