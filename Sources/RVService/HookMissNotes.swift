#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVFileStore

/// One hook stop rvd caused (down, slow, dropped, stopped, untrusted, an
/// unreadable reply): when, which agent, and the stop's rule id. Never the
/// command, its arguments, the cwd or any other request byte.
public struct HookMissNote: Codable, Equatable, Sendable {
    /// Seconds since the epoch.
    public var at: Int64
    /// The hook host (`claude`, `codex`, ...).
    public var agent: String
    /// The stop's rule id (`rv.hook/timeout`).
    public var reason: String
    /// How long the hook waited before it gave up, when it knows.
    public var waitedMs: Int64?

    public init(at: Int64, agent: String, reason: String, waitedMs: Int64? = nil) {
        self.at = at
        self.agent = agent
        self.reason = reason
        self.waitedMs = waitedMs
    }

    enum CodingKeys: String, CodingKey {
        case at, agent, reason
        case waitedMs = "waited_ms"
    }

    /// The families doctor names.
    public enum Kind: Equatable, Sendable {
        /// `rv.hook/timeout`: rvd did not answer within the hook's budget.
        case slow
        /// Absent, dropped or stopped.
        case down
        /// Failed its identity check or sent an unreadable reply.
        case untrusted
    }

    /// The C hook's and `HookObserveAll`'s note for a call rvd stopped
    /// that `rv observe on` let run. rvd did answer it: the budget stop
    /// (`SpendGate`), or an rvd past its own deadline or older than the
    /// switch. Doctor lists it apart and `RVDUptime` counts no miss.
    public static let observeRan = "rv.observe/ran"

    /// The agent wrappers' notes for a call that ran while observing
    /// without reaching rv at all (`rv-guard-*.py`: rv missing, not
    /// started, or the wrapper failed). A slow rv is `rv.hook/timeout`.
    public static let wrapperRan: Set<String> = ["rv.hook/rv-missing", "rv.hook/rv-failed", "rv.hook/wrapper"]

    public var kind: Kind {
        switch reason {
        // `rv observe on` let a stop rvd still sent run (`rv.c`): an rvd
        // past its own deadline or queue, or one older than the switch.
        case "rv.hook/timeout", HookMissNote.observeRan: .slow
        case "rv.hook/untrusted", "rv.hook/protocol": .untrusted
        default: .down
        }
    }
}

/// `~/.config/rv/hook-misses.jsonl`: the Swift twin of the C hook's miss
/// notes (`Sources/rv-c/rvd_state.c`, `rv_hook_miss_*`), with the same
/// line, caps and lock. Writes are best effort: a note that cannot land
/// never changes the stop it describes.
public enum HookMissNotes {
    public static let fileName = "hook-misses.jsonl"
    /// Same caps as `rvd_state.h`.
    public static let maxBytes = 64 * 1024
    public static let keepSeconds: Int64 = 7 * 24 * 60 * 60
    static let lineMax = 192
    /// The longest wait for another writer's lock (the C hook tries 20
    /// times, 5 ms apart).
    static let lockTimeout: Duration = .milliseconds(100)

    /// `<config>/hook-misses.jsonl`.
    public static func url(configDirectory: URL) -> URL {
        configDirectory.appendingPathComponent(fileName, isDirectory: false)
    }

    /// rv's config directory under the passwd home (never `$HOME`), as the
    /// C hook finds it.
    public static func passwdConfigDirectory() -> URL? {
        guard let home = UserRecord(uid: getuid())?.home else { return nil }
        guard home.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: home + "/.config/rv", isDirectory: true)
    }

    // MARK: Lines (pure)

    /// Closed vocabulary only: 1-48 bytes of `[a-z0-9./_-]`.
    static func fieldIsSafe(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.isEmpty == false, bytes.count <= 48 else { return false }
        return bytes.allSatisfy { byte in
            (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39)
                || byte == 0x2E || byte == 0x2F || byte == 0x5F || byte == 0x2D
        }
    }

    /// The note's line, newline included, byte for byte as the C hook
    /// writes it; nil when a field is outside the closed vocabulary.
    public static func line(_ note: HookMissNote) -> String? {
        guard note.at >= 0, fieldIsSafe(note.agent), fieldIsSafe(note.reason) else { return nil }
        let head = #"{"at":\#(note.at),"agent":"\#(note.agent)","reason":"\#(note.reason)""#
        let tail: String
        if let waited = note.waitedMs, waited >= 0 {
            tail = #","waited_ms":\#(waited)}"#
        } else {
            tail = "}"
        }
        let line = head + tail + "\n"
        return line.utf8.count <= lineMax ? line : nil
    }

    /// The `at` of one line (no newline), as `rv_hook_miss_retain` reads it.
    static func at(ofLine line: Substring) -> Int64? {
        let prefix = #"{"at":"#
        guard line.hasPrefix(prefix), line.hasSuffix("}") else { return nil }
        let digits = line.dropFirst(prefix.count).prefix { $0.isASCII && $0.isNumber }
        guard digits.isEmpty == false, digits.count <= 18,
              line.dropFirst(prefix.count + digits.count).first == ","
        else { return nil }
        return Int64(digits)
    }

    /// Whole note lines from the last `keepSeconds` (and at most a minute
    /// ahead of `now`), oldest dropped first until the rest fit `budget`.
    /// Twin of `rv_hook_miss_retain`. Pure.
    public static func retain(_ text: String, now: Int64, budget: Int) -> String {
        var lines: [Substring] = text.split(separator: "\n", omittingEmptySubsequences: false).dropLast().filter {
            guard let at = at(ofLine: $0) else { return false }
            return at >= now - keepSeconds && at <= now + 60
        }
        var size = lines.reduce(0) { $0 + $1.utf8.count + 1 }
        while size > budget, let first = lines.first {
            size -= first.utf8.count + 1
            lines.removeFirst()
        }
        return lines.map { $0 + "\n" }.joined()
    }

    /// Every readable note from the last week, oldest first. Lines that do
    /// not decode, or hold anything but the four fields, are skipped. Pure.
    public static func parse(_ text: String, now: Int64) -> [HookMissNote] {
        let decoder = JSONDecoder()
        return retain(text, now: now, budget: .max).split(separator: "\n").compactMap { line in
            guard let note = try? decoder.decode(HookMissNote.self, from: Data(line.utf8)),
                  fieldIsSafe(note.agent), fieldIsSafe(note.reason)
            else { return nil }
            return note
        }
    }

    // MARK: Files

    /// The notes at `url`: a regular file this user owns, no symlink, read
    /// up to twice the cap. Missing or refused reads as none.
    public static func read(url: URL, now: Int64) -> [HookMissNote] {
        // unsafe: open gets String arguments as C strings that live for the call; `&` passes pointers to
        // locals (`info`) that outlive the call.
        let fd = unsafe open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return [] }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard unsafe fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              let data = try? handle.read(upToCount: 2 * maxBytes)
        else { return [] }
        return parse(String(decoding: data, as: UTF8.self), now: now)
    }

    /// Appends `note` under the sidecar lock the C hook takes, compacting
    /// first when the file would pass `maxBytes`. Never creates rv's config
    /// directory. False when the note did not land; callers ignore it.
    @discardableResult
    public static func append(_ note: HookMissNote, configDirectory: URL, now: Int64) -> Bool {
        guard let line = line(note) else { return false }
        var isDirectory: ObjCBool = false
        // unsafe: `&` passes pointers to locals (`isDirectory`) that outlive the call.
        guard unsafe FileManager.default.fileExists(atPath: configDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { return false }
        let url = url(configDirectory: configDirectory)
        return JSONLAppendLog.withExclusiveLock(at: url, lockTimeout: lockTimeout) { locked in
            appendLocked(Array(line.utf8), to: locked, now: now)
        } ?? false
    }

    /// Runs under the lock.
    private static func appendLocked(_ line: [UInt8], to url: URL, now: Int64) -> Bool {
        // unsafe: open gets String arguments as C strings that live for the call; `&` passes pointers to
        // locals (`last`) that outlive the call.
        var fd = unsafe open(url.path, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return false }
        defer { if fd >= 0 { close(fd) } }
        guard var size = ownedSize(fd) else { return false }
        if size + line.count > maxBytes {
            guard compact(url, fd: fd, now: now) else { return false }
            close(fd)
            fd = unsafe open(url.path, O_RDWR | O_APPEND | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0, let compacted = ownedSize(fd) else { return false }
            size = compacted
        }
        guard size + line.count <= maxBytes else { return false }
        var record = line
        if size > 0 {
            var last: UInt8 = 0
            if unsafe pread(fd, &last, 1, off_t(size - 1)) == 1, last != UInt8(ascii: "\n") {
                record.insert(UInt8(ascii: "\n"), at: 0)
            }
        }
        return record.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return false }
            return unsafe write(fd, base, buffer.count) == buffer.count
        }
    }

    /// The size of an owner-only regular file this user owns, else nil.
    private static func ownedSize(_ fd: Int32) -> Int? {
        var info = stat()
        // One link only: never append to another file through a hard link.
        // unsafe: `&` passes pointers to locals (`info`) that outlive the call.
        guard unsafe fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              info.st_nlink == 1, (info.st_mode & mode_t(S_IRWXG | S_IRWXO)) == 0
        else { return nil }
        return Int(info.st_size)
    }

    /// Keeps `retain`'s rows within half the cap: temp file, then rename.
    private static func compact(_ url: URL, fd: Int32, now: Int64) -> Bool {
        let end = lseek(fd, 0, SEEK_END)
        guard end >= 0 else { return false }
        let from = max(0, Int(end) - 2 * maxBytes)
        var bytes = [UInt8](repeating: 0, count: Int(end) - from)
        // unsafe: open, rename, unlink get String arguments as C strings that live for the call; buffer
        // pointers are used only inside their closure, with the buffer's own count.
        let got = bytes.withUnsafeMutableBytes { unsafe pread(fd, $0.baseAddress, $0.count, off_t(from)) }
        guard got >= 0 else { return false }
        let kept = retain(String(decoding: bytes.prefix(got), as: UTF8.self), now: now, budget: maxBytes / 2)
        let temp = url.path + ".tmp"
        unsafe unlink(temp)
        let out = unsafe open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard out >= 0 else { return false }
        let data = Array(kept.utf8)
        let wrote = data.withUnsafeBytes { unsafe data.isEmpty ? 0 : write(out, $0.baseAddress, $0.count) }
        let synced = fsync(out) == 0
        close(out)
        guard wrote == data.count, synced, unsafe rename(temp, url.path) == 0 else {
            unsafe unlink(temp)
            return false
        }
        return true
    }

    /// The hook's live writer: notes under the passwd home, as the C hook.
    @Sendable public static func live(_ note: HookMissNote) {
        guard let directory = passwdConfigDirectory() else { return }
        append(note, configDirectory: directory, now: note.at)
    }
}
