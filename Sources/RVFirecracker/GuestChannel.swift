import Dispatch
import Foundation
import Glibc
import RVBoxHost

/// The way into one Firecracker VM: a unix socket that connects to a vsock
/// port of the guest after `CONNECT <port>`. Every command has a connection
/// of its own.
package struct GuestChannel: Sendable {
    package let socketPath: String
    /// Seconds the VM may take to answer a connect.
    let patience: Int
    /// Seconds it may take to accept a write. The guest always reads
    /// (``GuestWire/stdinWindow``), so a longer wait is a VM that hangs.
    private static let writePatience = 30

    package init(socketPath: String, patience seconds: Int = 10) {
        self.socketPath = socketPath
        patience = seconds
    }

    /// A connection to rv's program in the guest. A VM that hangs takes
    /// ``patience`` to say so, and no task's thread waits for it.
    package func connect() async throws(GuestChannelError) -> Int32 {
        let result = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: open()) }
        }
        return try result.get()
    }

    private func open() -> Result<Int32, GuestChannelError> {
        do throws(GuestChannelError) {
            return .success(try dial(GuestWire.port, writePatience: Self.writePatience))
        } catch {
            return .failure(error)
        }
    }

    /// A connection to `port` of the guest, on the caller's thread.
    /// `writePatience`: seconds it may take to accept a write, 0 for ever.
    func dial(_ port: UInt32, writePatience: Int) throws(GuestChannelError) -> Int32 {
        guard let fd = connectUnix(path: socketPath) else {
            throw .notAnswering(errorText())
        }
        var limit = timeval(tv_sec: patience, tv_usec: 0)
        // unsafe: setsockopt copies the local `limit`, whose size it is given.
        func set(_ option: Int32) -> Bool {
            unsafe setsockopt(fd, SOL_SOCKET, option, &limit, socklen_t(MemoryLayout<timeval>.size)) == 0
        }
        guard set(SO_RCVTIMEO), set(SO_SNDTIMEO),
            writeAll(fd, Array("CONNECT \(port)\n".utf8)), Self.isAccepted(fd)
        else {
            HostSocket.close(fd)
            throw .notAnswering("no guest program listens")
        }
        // From here an agent may be quiet for as long as it likes.
        limit.tv_sec = 0
        let quiet = set(SO_RCVTIMEO)
        limit.tv_sec = writePatience
        guard quiet, set(SO_SNDTIMEO) else {
            HostSocket.close(fd)
            throw .notAnswering(errorText())
        }
        return fd
    }

    /// `OK <host port>\n`, read a byte at a time: what follows is the
    /// guest program's.
    private static func isAccepted(_ fd: Int32) -> Bool {
        var line: [UInt8] = []
        while line.count < 32 {
            var byte: [UInt8] = [0]
            let count = readSome(fd, &byte)
            if count < 0, errno == EINTR { continue }
            guard count == 1 else { return false }
            if byte == [UInt8(ascii: "\n")] { return line.starts(with: Array("OK ".utf8)) }
            line += byte
        }
        return false
    }

    /// Whether the guest answers within `limit`. `isAlive` false (the VM
    /// ended) stops the wait.
    package func waitReady(within limit: Duration, isAlive: @Sendable () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline, isAlive(), Task.isCancelled == false {
            if let fd = try? await connect() {
                HostSocket.close(fd)
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    /// Asks the guest to write its disks out and end the VM.
    package func powerOff() async throws(GuestChannelError) {
        let fd = try await connect()
        defer { HostSocket.close(fd) }
        guard writeAll(fd, GuestWire.frame("P")) else { throw .lost }
    }
}
