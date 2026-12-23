#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import Synchronization

/// What a workspace host this process spawned wrote to stderr, so a host
/// that quits before it is ready says why (22 Dec 2026: "The box helper
/// quit while the box was starting" with no reason; the host's stderr
/// went to /dev/null). Its stderr is a temporary file removed from the
/// folder at once: it lives only while the host or this process holds it,
/// and nothing is left on disk. This process keeps its own descriptor,
/// keyed by the host's pid, and reads the last lines back once the host
/// has quit.
package enum WorkspaceHostSaid {
    /// Descriptors kept at most; the oldest is closed past this, so a
    /// long-lived spawner never piles them up.
    static let kept = 8
    /// The most read back from the end of the file.
    static let tail = 4096

    private struct Held {
        var order: [pid_t] = []
        var files: [pid_t: Int32] = [:]

        /// Keeps `fd` for `pid`; returns the descriptors to close: an
        /// earlier host's with the same pid, and the oldest past `kept`.
        mutating func keep(_ fd: Int32, for pid: pid_t) -> [Int32] {
            var dropped: [Int32] = []
            // A pid used again: the earlier host's file goes.
            if let earlier = files.removeValue(forKey: pid) {
                order.removeAll { $0 == pid }
                dropped.append(earlier)
            }
            order.append(pid)
            files[pid] = fd
            while order.count > WorkspaceHostSaid.kept {
                let oldest = order.removeFirst()
                if let file = files.removeValue(forKey: oldest) { dropped.append(file) }
            }
            return dropped
        }
    }

    private static let held = Mutex(Held())

    /// A fresh, already-unlinked file for a host's stderr; nil when none
    /// could be made (the host then writes to /dev/null, as before).
    static func open() -> Int32? {
        var template = Array((NSTemporaryDirectory() + "/rv-host-said-XXXXXX").utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else { return nil }
        let path = String(nulTerminated: template)
        unlink(path)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        return fd
    }

    static func keep(_ fd: Int32, for pid: pid_t) {
        let dropped = held.withLock { $0.keep(fd, for: pid) }
        dropped.forEach { _ = close($0) }
    }

    /// The host's last lines, joined as one line (``BoxStartFailureNote/text(_:)``);
    /// nil when this process spawned no such host or it wrote nothing.
    /// The descriptor is closed: a second call says nothing.
    package static func take(_ pid: pid_t) -> String? {
        guard let fd = held.withLock({ state -> Int32? in
            state.order.removeAll { $0 == pid }
            return state.files.removeValue(forKey: pid)
        }) else { return nil }
        defer { _ = close(fd) }
        let size = lseek(fd, 0, SEEK_END)
        guard size > 0 else { return nil }
        let start = max(0, Int(size) - tail)
        var bytes = [UInt8](repeating: 0, count: Int(size) - start)
        let read = pread(fd, &bytes, bytes.count, off_t(start))
        guard read > 0 else { return nil }
        return lastWords(Array(bytes.prefix(read)))
    }

    /// Pure: the last lines of `bytes` as one line.
    static func lastWords(_ bytes: [UInt8]) -> String? {
        let lines = String(decoding: bytes, as: UTF8.self).split(separator: "\n").map(String.init)
        return BoxStartFailureNote.text(lines)
    }
}
