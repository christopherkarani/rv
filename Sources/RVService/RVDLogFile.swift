#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import RVDomain
import RVPolicy

public enum RVDLogFileError: Error, Sendable, Equatable {
    case directoryUnusable(String)
    case fileUnusable(String)
}

/// rvd's diagnostic log.
///
/// launchd starts rvd with stderr on /dev/null, so a launch failure or a
/// degraded transport used to vanish. When stderr is discarded, rvd points
/// it at an owner-only file instead; a caller that reads stderr (terminal,
/// test, systemd's journal) keeps it.
///
/// rvd's lifecycle lines go here (launch failures, transport warnings),
/// plus two request-time diagnostics, each at most one line a minute:
/// dropped audit writes (`AuditDropLog`, naming rv's own audit file) and
/// hooks that ran past their deadline (`SlowHookLog`: host, door, rule id
/// and phase timings). Neither carries command text, the paths an agent
/// touched, session ids or secrets. Growth is bounded by rotating at
/// startup and then every `rotationCheckInterval` while rvd runs (it stays
/// up for days): at most about `maxBytes` per generation, one previous
/// generation.
public enum RVDLogFile {
    public static let maxBytes = 1 << 20
    static let maxLineBytes = 512
    public static let rotationCheckInterval: Duration = .seconds(60)

    /// macOS: `~/Library/Logs/rv/rvd.log`. Elsewhere: the XDG state default.
    public static func path(home: String) -> String {
        #if os(macOS)
        return launchdPath(home: home)
        #else
        return home + "/.local/state/rv/rvd.log"
        #endif
    }

    /// Where the rvd that launchd runs logs. Text about the launchd job
    /// names this one on every platform: that job exists only on macOS,
    /// whatever platform built the text.
    public static func launchdPath(home: String) -> String {
        home + "/Library/Logs/rv/rvd.log"
    }

    /// Redirects stderr into the log when it is discarded. Returns the log
    /// path when it did; nil when stderr was kept or the log is unusable
    /// (the daemon still runs, just as before).
    @discardableResult
    public static func captureDiscardedStderr() -> String? {
        guard isDiscarded(STDERR_FILENO), let home = HomeDirectory.processValidatedHome() else {
            return nil
        }
        let path = path(home: home)
        guard let fd = try? open(path: path, maxBytes: maxBytes) else { return nil }
        let moved = dup2(fd, STDERR_FILENO) == STDERR_FILENO
        close(fd)
        guard moved else { return nil }
        let pid = getpid()
        try? FileHandle.standardError.write(contentsOf: Data(line("rvd \(RVDLaunch.versionLine) pid \(pid) started").utf8))
        return path
    }

    /// One timestamped log line. Every scalar `DisplayedText.needsEscape`
    /// flags (C0, DEL and C1 controls, line and paragraph separators, bidi
    /// and other format characters) becomes a space, so a message can never
    /// forge another line, reorder one, or paint a terminal. The whole line
    /// is capped at `maxLineBytes`, cut between scalars.
    public static func line(_ message: String, now: Date = Date()) -> String {
        var text = String.UnicodeScalarView()
        var bytes = 0
        for scalar in "\(now.formatted(.iso8601)) \(message)".unicodeScalars {
            let shown: Unicode.Scalar = DisplayedText.needsEscape(scalar) ? " " : scalar
            let width = UTF8.width(shown)
            guard bytes + width <= maxLineBytes else { break }
            text.append(shown)
            bytes += width
        }
        return String(text) + "\n"
    }

    /// The error's own description (enum case names for rvd's launch
    /// errors). Launch errors carry no request data.
    public static func describe(_ error: any Error) -> String {
        String(describing: error)
    }

    /// Rotates the log `fd` writes to once it reaches `maxBytes`: renames it
    /// to `path.1`, opens a fresh `path` and points `fd` at it. Only when
    /// `fd` is that very file (stderr kept by a terminal or the journal is
    /// left alone). True when it rotated.
    @discardableResult
    public static func rotateIfFull(fd: Int32 = STDERR_FILENO, path: String, maxBytes: Int = maxBytes) -> Bool {
        var current = stat()
        // unsafe: lstat gets String arguments as C strings that live for the call; `&` passes pointers to
        // locals (`current`, `onDisk`) that outlive the call.
        guard unsafe fstat(fd, &current) == 0, isRegularFile(current), Int(current.st_size) >= maxBytes else {
            return false
        }
        var onDisk = stat()
        guard unsafe lstat(path, &onDisk) == 0, onDisk.st_dev == current.st_dev, onDisk.st_ino == current.st_ino,
            let fresh = try? open(path: path, maxBytes: maxBytes)
        else { return false }
        defer { close(fresh) }
        return dup2(fresh, fd) == fd
    }

    /// True when `fd` is closed or is /dev/null.
    static func isDiscarded(_ fd: Int32) -> Bool {
        var current = stat()
        // unsafe: stat gets String arguments as C strings that live for the call; `&` passes pointers to
        // locals (`current`, `null`) that outlive the call.
        guard unsafe fstat(fd, &current) == 0 else { return true }
        var null = stat()
        guard unsafe stat("/dev/null", &null) == 0 else { return false }
        return current.st_dev == null.st_dev && current.st_ino == null.st_ino
    }

    /// Opens `path` for append, owner-only, after rotating it to `path.1`
    /// once it reaches `maxBytes`. Refuses symlinks and anything not owned
    /// by this user, so the log cannot be aimed at another file.
    static func open(path: String, maxBytes: Int) throws(RVDLogFileError) -> Int32 {
        let directory = (path as NSString).deletingLastPathComponent
        try prepareDirectory(directory)
        var existing = stat()
        // unsafe: lstat, rename get String arguments as C strings that live for the call; `&` passes pointers
        // to locals (`existing`, `opened`) that outlive the call.
        if unsafe lstat(path, &existing) == 0 {
            guard isRegularFile(existing), existing.st_uid == geteuid() else {
                throw .fileUnusable(path)
            }
            if Int(existing.st_size) >= maxBytes, unsafe rename(path, path + ".1") != 0 {
                throw .fileUnusable(path)
            }
        }
        let fd = systemOpen(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw .fileUnusable(path) }
        var opened = stat()
        guard unsafe fstat(fd, &opened) == 0, isRegularFile(opened), opened.st_uid == geteuid(),
            fchmod(fd, 0o600) == 0
        else {
            close(fd)
            throw .fileUnusable(path)
        }
        return fd
    }

    private static func prepareDirectory(_ directory: String) throws(RVDLogFileError) {
        do {
            try FileManager.default.createDirectory(
                atPath: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw .directoryUnusable(directory)
        }
        var info = stat()
        // unsafe: chmod, lstat get String arguments as C strings that live for the call; `&` passes pointers
        // to locals (`info`) that outlive the call.
        guard unsafe lstat(directory, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
            info.st_uid == geteuid(), unsafe chmod(directory, 0o700) == 0
        else {
            throw .directoryUnusable(directory)
        }
    }

    private static func isRegularFile(_ info: stat) -> Bool {
        (info.st_mode & S_IFMT) == S_IFREG
    }
}

/// `open(2)` under a name that cannot collide with `RVDLogFile.open`.
private func systemOpen(_ path: String, _ flags: Int32, _ mode: mode_t) -> Int32 {
    // unsafe: open gets String arguments as C strings that live for the call.
    unsafe open(path, flags, mode)
}
