#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import enum RVDomain.PathText

/// rvd's uptime record: one JSON line per lifecycle event, so how often rvd
/// is down, stalled or slow can be measured instead of guessed.
///
/// Lines carry no command text, paths, session ids or secrets: an event
/// kind, rvd's pid and version, and durations or counts. The file sits in
/// its own owner-only directory beside rvd's log (`directoryName`), an
/// `RVWiringPaths` entry, so an agent can neither forge a clean record nor
/// hide a bad one. It rotates to `health.jsonl.1` at `maxBytes`, about a
/// week of a busy Mac. Writing is best effort: a record that cannot be
/// written never changes what rvd decides or whether it serves.
///
/// Unanswered hook calls are recorded by the hooks themselves (rvd cannot
/// see a call it never answered); `RVDHealthSummary` reads both.
public struct RVDHealthLog: Sendable {
    public static let directoryName = "rvd-health"
    public static let fileName = "health.jsonl"
    /// Touched while rvd serves; a start reads its age to say how long the
    /// last run has been gone when that run ended without an orderly stop.
    public static let aliveFileName = "rvd-alive"
    public static let maxBytes = 1 << 20

    public let path: String

    public init(path: String) {
        self.path = path
    }

    public static func live(home: String) -> RVDHealthLog {
        let logs = PathText.deletingLastComponent(RVDLogFile.path(home: home))
        return RVDHealthLog(path: logs + "/" + directoryName + "/" + fileName)
    }

    var directory: String { PathText.deletingLastComponent(path) }
    public var alivePath: String { directory + "/" + Self.aliveFileName }

    /// Appends one event. Owner-only, no symlinks, one `write` of a line
    /// well under `PIPE_BUF` (`O_APPEND` keeps concurrent writers whole).
    public func append(_ event: RVDHealthEvent) {
        guard let line = Self.encode(event) else { return }
        guard let fd = try? RVDLogFile.open(path: path, maxBytes: Self.maxBytes) else { return }
        defer { close(fd) }
        // unsafe: buffer pointers are used only inside their closure, with the buffer's own count.
        _ = unsafe line.withUnsafeBytes { unsafe write(fd, $0.baseAddress, $0.count) }
    }

    /// Marks rvd alive now: creates the alive file or bumps its mtime.
    public func touchAlive() {
        let fd = systemOpen(alivePath, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var info = stat()
        // unsafe: `&` passes pointers to locals (`info`) that outlive the call.
        guard unsafe fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid() else { return }
        _ = futimes(fd, nil)
    }

    /// When the alive file was last touched; nil when absent or unusable.
    public func lastAlive() -> Date? {
        var info = stat()
        // unsafe: lstat gets String arguments as C strings that live for the call; `&` passes pointers to
        // locals (`info`) that outlive the call.
        guard unsafe lstat(alivePath, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid() else {
            return nil
        }
        #if canImport(Darwin)
        let seconds = info.st_mtimespec.tv_sec
        #else
        let seconds = info.st_mtim.tv_sec
        #endif
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    /// Events in the current file and its rotated predecessor, oldest first.
    /// Unreadable lines are skipped.
    public func read() -> [RVDHealthEvent] {
        (Self.lines(at: path + ".1") + Self.lines(at: path)).compactMap(Self.decode)
    }

    static func lines(at path: String) -> [Substring] {
        let fd = systemOpen(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var info = stat()
        // unsafe: `&` passes pointers to locals (`info`) that outlive the call.
        guard unsafe fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid(),
            Int(info.st_size) <= maxBytes * 2
        else { return [] }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try? handle.readToEnd(), let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n")
    }

    static func encode(_ event: RVDHealthEvent) -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var data = try? encoder.encode(event) else { return nil }
        data.append(UInt8(ascii: "\n"))
        return data
    }

    static func decode(_ line: Substring) -> RVDHealthEvent? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(RVDHealthEvent.self, from: Data(line.utf8))
    }

    private static func systemOpen(_ path: String, _ flags: Int32, _ mode: mode_t) -> Int32 {
        #if canImport(Darwin)
        // unsafe: open get String arguments as C strings that live for the call.
        unsafe Darwin.open(path, flags, mode)
        #else
        // unsafe: open gets String arguments as C strings that live for the call.
        unsafe Glibc.open(path, flags, mode)
        #endif
    }

    private func systemOpen(_ path: String, _ flags: Int32, _ mode: mode_t) -> Int32 {
        Self.systemOpen(path, flags, mode)
    }
}

/// One line of `RVDHealthLog`.
public struct RVDHealthEvent: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// rvd started. `previous` says how the last run ended.
        case start
        /// rvd held its listeners in the startup crash-loop wait (`ms`).
        /// Every hook call meanwhile times out.
        case backoffWait = "backoff_wait"
        /// rvd answers calls; `ms` since its start.
        case serving
        /// An orderly exit; `reason` says which.
        case stop
        /// rvd's runtime took `ms` to answer a ping (over `RVDStallGuard`'s
        /// report threshold, under its hang limit).
        case stall
        /// rvd's runtime did not answer for `ms`; rvd exits so its
        /// supervisor starts a fresh one.
        case hangExit = "hang_exit"
        /// One minute of answered calls: `count`, `p50`, `p95`, `max` (ms),
        /// `slow` (over one second).
        case calls
        /// The owner restarted or set up rvd (`rv service restart|start`,
        /// `rv setup`).
        case ownerRestart = "owner_restart"
    }

    public enum Previous: String, Codable, Sendable {
        /// No earlier run on record.
        case none
        /// The last run logged an orderly stop or hang exit.
        case clean
        /// The last run ended without one: a crash, a kill, a forced stop,
        /// a power loss.
        case unclean
    }

    public var at: Date
    public var event: Kind
    public var pid: Int32
    public var version: String?
    public var reason: String?
    public var previous: Previous?
    /// For `start` after an unclean end: seconds from the last run's last
    /// sign of life to this start.
    public var goneSeconds: Int?
    public var ms: Int?
    public var count: Int?
    public var p50: Int?
    public var p95: Int?
    public var max: Int?
    public var slow: Int?

    public init(
        at: Date = Date(),
        event: Kind,
        pid: Int32 = getpid(),
        version: String? = nil,
        reason: String? = nil,
        previous: Previous? = nil,
        goneSeconds: Int? = nil,
        ms: Int? = nil,
        count: Int? = nil,
        p50: Int? = nil,
        p95: Int? = nil,
        max: Int? = nil,
        slow: Int? = nil
    ) {
        self.at = at
        self.event = event
        self.pid = pid
        self.version = version
        self.reason = reason
        self.previous = previous
        self.goneSeconds = goneSeconds
        self.ms = ms
        self.count = count
        self.p50 = p50
        self.p95 = p95
        self.max = max
        self.slow = slow
    }

    /// Whether this event ends a run on purpose.
    var endsRunCleanly: Bool { event == .stop || event == .hangExit }

    /// Whether the stall guard's tick wrote it, which says nothing about how
    /// the run went on.
    var isWatchLine: Bool { event == .calls || event == .stall }
}

/// Stop reasons rvd writes (fixed vocabulary).
public enum RVDStopReason: String, Sendable {
    /// The rvd binary was replaced on disk (an upgrade): drained and exited.
    case replaced
    /// Idle exit (`--idle-exit-seconds`).
    case idle
    /// Draining after a replaced binary took longer than the cap.
    case drainTimeout = "drain_timeout"
}
