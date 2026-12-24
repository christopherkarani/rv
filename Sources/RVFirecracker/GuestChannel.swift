#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Dispatch
import Foundation
import RVBoxHost

/// The way into one Firecracker VM: a unix socket that connects to the
/// guest's vsock port after `CONNECT <port>`. Every command has a
/// connection of its own.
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
        do throws(GuestChannelError) { return .success(try openOrThrow()) } catch { return .failure(error) }
    }

    private func openOrThrow() throws(GuestChannelError) -> Int32 {
        guard let fd = connectUnix(path: socketPath) else {
            throw .notAnswering(String(cString: strerror(errno)))
        }
        var limit = timeval(tv_sec: patience, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, size) == 0,
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, size) == 0,
            writeAll(fd, Array("CONNECT \(GuestWire.port)\n".utf8)), Self.isAccepted(fd)
        else {
            HostSocket.close(fd)
            throw .notAnswering("no guest program listens")
        }
        // From here an agent may be quiet for as long as it likes.
        limit.tv_sec = 0
        let quiet = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, size) == 0
        limit.tv_sec = Self.writePatience
        guard quiet, setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, size) == 0 else {
            HostSocket.close(fd)
            throw .notAnswering(String(cString: strerror(errno)))
        }
        return fd
    }

    /// `OK <host port>\n`, read a byte at a time: what follows is the
    /// guest program's.
    private static func isAccepted(_ fd: Int32) -> Bool {
        var line: [UInt8] = []
        while line.count < 32 {
            var byte: UInt8 = 0
            let count = read(fd, &byte, 1)
            if count < 0, errno == EINTR { continue }
            guard count == 1 else { return false }
            if byte == UInt8(ascii: "\n") { return line.starts(with: Array("OK ".utf8)) }
            line.append(byte)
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
