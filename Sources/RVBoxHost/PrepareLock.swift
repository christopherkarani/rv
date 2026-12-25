#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Exclusive advisory lock that serializes `prepare` runs.
package final class PrepareLock {
    private let descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    /// Takes the lock. When another prepare holds it, says so once
    /// (`reporter.waiting`) and passes that one's progress on until it is
    /// free, instead of blocking with nothing on screen.
    package static func acquire(path: URL, reporter: PrepareReporter) async throws -> PrepareLock {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(path.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw SetupError("cannot open \(path.path): \(String(cString: strerror(errno)))") }
        var said = false
        while true {
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return PrepareLock(descriptor: descriptor) }
            guard errno == EWOULDBLOCK || errno == EINTR else {
                let reason = String(cString: strerror(errno))
                HostSocket.close(descriptor)
                throw SetupError("cannot lock \(path.path): \(reason)")
            }
            if said == false {
                reporter.waiting()
                said = true
            }
            reporter.relayOther()
            do {
                try await Task.sleep(nanoseconds: 250_000_000)
            } catch {
                HostSocket.close(descriptor)
                throw error
            }
        }
    }

    package func release() {
        HostSocket.close(descriptor)
    }
}
