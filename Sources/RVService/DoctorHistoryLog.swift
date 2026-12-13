#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVFileStore

/// `~/.config/rv/doctor-history.jsonl`: one line for each thing that broke,
/// healed, was fixed by the person or waits on them (`DoctorHistoryEvent`).
/// The same file rules as the hook miss notes (`HookMissNotes`): flocked,
/// `O_APPEND | O_NOFOLLOW`, a regular file this user owns with one link and
/// mode 0600, a week kept and 64 KiB at most. Writes are best effort: a line
/// that cannot land never changes a heal or a fix.
public enum DoctorHistoryLog {
    public static let fileName = "doctor-history.jsonl"
    /// When the person last looked (`rv`, `rv status`, `rv doctor`).
    public static let seenFileName = "doctor-history.seen"
    public static let maxBytes = 64 * 1024
    public static let keepSeconds: Int64 = 7 * 24 * 60 * 60
    static let lineMax = 512
    static let lockTimeout: Duration = .milliseconds(200)

    public static func url(configDirectory: URL) -> URL {
        configDirectory.appendingPathComponent(fileName, isDirectory: false)
    }

    // MARK: Lines (pure)

    /// The event's line, newline included; nil when a field is outside its
    /// vocabulary.
    public static func line(_ event: DoctorHistoryEvent) -> String? {
        guard event.isSafe else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(event) else { return nil }
        let line = String(decoding: data, as: UTF8.self) + "\n"
        return line.utf8.count <= lineMax ? line : nil
    }

    /// One line's event, when it decodes and every field is safe.
    static func event(ofLine line: Substring) -> DoctorHistoryEvent? {
        guard line.utf8.count <= lineMax,
              let event = try? JSONDecoder().decode(DoctorHistoryEvent.self, from: Data(line.utf8)),
              event.isSafe
        else { return nil }
        return event
    }

    /// Whole lines from the last `keepSeconds` (and at most a minute ahead
    /// of `now`), oldest dropped first until the rest fit `budget`. Pure.
    public static func retain(_ text: String, now: Int64, budget: Int) -> String {
        var lines: [Substring] = text.split(separator: "\n", omittingEmptySubsequences: false).dropLast().filter {
            guard let event = event(ofLine: $0) else { return false }
            return event.at >= now - keepSeconds && event.at <= now + 60
        }
        var size = lines.reduce(0) { $0 + $1.utf8.count + 1 }
        while size > budget, let first = lines.first {
            size -= first.utf8.count + 1
            lines.removeFirst()
        }
        return lines.map { $0 + "\n" }.joined()
    }

    /// Every readable event from the last week, oldest first. Pure.
    public static func parse(_ text: String, now: Int64) -> [DoctorHistoryEvent] {
        retain(text, now: now, budget: .max).split(separator: "\n").compactMap { event(ofLine: $0) }
            .sorted { $0.at < $1.at }
    }

    // MARK: Files

    /// The events at `url`: a regular file this user owns, no symlink, read
    /// up to twice the cap. Missing or refused reads as none.
    public static func read(url: URL, now: Int64) -> [DoctorHistoryEvent] {
        guard let data = ownedRead(url, limit: 2 * maxBytes) else { return [] }
        return parse(String(decoding: data, as: UTF8.self), now: now)
    }

    /// Appends `events` under the file's lock, compacting first when the
    /// file would pass `maxBytes`. Never creates rv's config directory.
    /// False when they did not land; callers ignore it.
    @discardableResult
    public static func append(_ events: [DoctorHistoryEvent], configDirectory: URL, now: Int64) -> Bool {
        let lines = events.compactMap(line)
        guard lines.isEmpty == false, lines.count == events.count else { return false }
        var isDirectory: ObjCBool = false
        // unsafe: `&` passes pointers to locals (`isDirectory`) that outlive the call.
        guard unsafe FileManager.default.fileExists(atPath: configDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { return false }
        let url = url(configDirectory: configDirectory)
        return JSONLAppendLog.withExclusiveLock(at: url, lockTimeout: lockTimeout) { locked in
            appendLocked(Array(lines.joined().utf8), to: locked, now: now)
        } ?? false
    }

    /// Runs under the lock.
    private static func appendLocked(_ bytes: [UInt8], to url: URL, now: Int64) -> Bool {
        // unsafe: open gets String arguments as C strings that live for the call; `&` passes pointers to
        // locals (`last`) that outlive the call.
        var fd = unsafe open(url.path, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return false }
        defer { if fd >= 0 { close(fd) } }
        guard var size = ownedSize(fd) else { return false }
        if size + bytes.count > maxBytes {
            guard compact(url, fd: fd, now: now) else { return false }
            close(fd)
            fd = unsafe open(url.path, O_RDWR | O_APPEND | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0, let compacted = ownedSize(fd) else { return false }
            size = compacted
        }
        guard size + bytes.count <= maxBytes else { return false }
        var record = bytes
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

    /// The size of an owner-only regular file with one link this user owns.
    static func ownedSize(_ fd: Int32) -> Int? {
        var info = stat()
        // unsafe: `&` passes pointers to locals (`info`) that outlive the call.
        guard unsafe fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              info.st_nlink == 1, (info.st_mode & mode_t(S_IRWXG | S_IRWXO)) == 0
        else { return nil }
        return Int(info.st_size)
    }

    /// Up to `limit` bytes of a regular file this user owns, never through
    /// a symlink.
    public static func ownedRead(_ url: URL, limit: Int) -> Data? {
        // unsafe: open gets String arguments as C strings that live for the call; `&` passes pointers to
        // locals (`info`) that outlive the call.
        let fd = unsafe open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard unsafe fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else { return nil }
        return try? handle.read(upToCount: limit) ?? Data()
    }

    /// Keeps `retain`'s rows within half the cap: temp file, then rename.
    private static func compact(_ url: URL, fd: Int32, now: Int64) -> Bool {
        let end = lseek(fd, 0, SEEK_END)
        guard end >= 0 else { return false }
        let from = max(0, Int(end) - 2 * maxBytes)
        var bytes = [UInt8](repeating: 0, count: Int(end) - from)
        // unsafe: buffer pointers are used only inside their closure, with the buffer's own count.
        let got = bytes.withUnsafeMutableBytes { unsafe pread(fd, $0.baseAddress, $0.count, off_t(from)) }
        guard got >= 0 else { return false }
        let kept = retain(String(decoding: bytes.prefix(got), as: UTF8.self), now: now, budget: maxBytes / 2)
        return replace(url, with: Array(kept.utf8))
    }

    /// Writes `data` to `url` through an owner-only temporary file and a
    /// rename, never through a link.
    static func replace(_ url: URL, with data: [UInt8]) -> Bool {
        let temp = url.path + ".tmp"
        // unsafe: open, rename, unlink get String arguments as C strings that live for the call; buffer
        // pointers are used only inside their closure, with the buffer's own count.
        unsafe unlink(temp)
        let out = unsafe open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard out >= 0 else { return false }
        let wrote = data.withUnsafeBytes { unsafe data.isEmpty ? 0 : write(out, $0.baseAddress, $0.count) }
        let synced = fsync(out) == 0
        close(out)
        guard wrote == data.count, synced, unsafe rename(temp, url.path) == 0 else {
            unsafe unlink(temp)
            return false
        }
        return true
    }

    // MARK: Last seen

    /// When the person last ran `rv` or `rv doctor`; nil when never.
    public static func lastSeen(configDirectory: URL) -> Int64? {
        let url = configDirectory.appendingPathComponent(seenFileName, isDirectory: false)
        guard let data = ownedRead(url, limit: 32) else { return nil }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.isEmpty == false, text.count <= 18, text.allSatisfy(\.isASCII), let value = Int64(text),
              value >= 0
        else { return nil }
        return value
    }

    /// Records that the person looked at `now`. Never creates rv's config
    /// directory; best effort.
    @discardableResult
    public static func markSeen(configDirectory: URL, now: Int64) -> Bool {
        var isDirectory: ObjCBool = false
        // unsafe: `&` passes pointers to locals (`isDirectory`) that outlive the call.
        guard now >= 0, unsafe FileManager.default.fileExists(atPath: configDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { return false }
        let url = configDirectory.appendingPathComponent(seenFileName, isDirectory: false)
        return replace(url, with: Array("\(now)\n".utf8))
    }
}
