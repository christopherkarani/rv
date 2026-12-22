import Foundation

/// Why `rv-microvm run` gave up before the agent started, in its own
/// words, so rv can say it. The host only learns that the box never
/// checked in (`apply(seatbeltNotEstablished)`); the run's own reason went
/// to a terminal nobody showed (21 Dec 2026: a box that stopped 6 s after
/// booting read as "your Mac was busy").
///
/// One short file beside the box's disks, owner-only, written by the run
/// that failed and read by the rv that launched it. Text only, never a
/// key: the run's lines are its own setup messages and holder refusals.
///
/// Shared with `Packages/rv-microvm` (RVMicroVMCore links this file).
public enum BoxStartFailureNote {
    package static let fileName = "start-failure.txt"
    /// The most a note keeps; the rest of a long reason is cut.
    package static let longest = 600

    package static func path(directory: String) -> String { "\(directory)/\(fileName)" }

    /// The note's text from `lines`: the last few non-empty lines, one
    /// line each, printable ASCII-safe, at most ``longest`` bytes.
    package static func text(_ lines: [String]) -> String? {
        let kept = lines
            .map { $0.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7f }.map(String.init).joined() }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.isEmpty == false }
            .suffix(3)
        guard kept.isEmpty == false else { return nil }
        let joined = kept.joined(separator: " · ")
        return joined.utf8.count <= longest ? joined : String(decoding: Array(joined.utf8.prefix(longest)), as: UTF8.self)
    }

    /// Replaces the note in `directory` (owner-only). Best effort: a note
    /// that can't be written leaves rv with its general words.
    package static func write(_ lines: [String], directory: String) {
        guard let text = text(lines) else { return }
        let path = path(directory: directory)
        let temporary = "\(path).\(getpid())"
        guard FileManager.default.createFile(
            atPath: temporary, contents: Data("\(text)\n".utf8), attributes: [.posixPermissions: 0o600])
        else { return }
        if rename(temporary, path) != 0 { unlink(temporary) }
    }

    package static func remove(directory: String) {
        unlink(path(directory: directory))
    }

    /// The note in `directory`, when it was written at or after `since`
    /// (an older one is another start's) and is a regular file.
    package static func read(directory: String, since: Date) -> String? {
        let path = path(directory: directory)
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= longest * 4 else {
            return nil
        }
        #if canImport(Darwin)
        let written = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
        #else
        let written = Date(timeIntervalSince1970: TimeInterval(info.st_mtim.tv_sec))
        #endif
        guard written.timeIntervalSince(since) >= -1,
            let data = FileManager.default.contents(atPath: path)
        else { return nil }
        return text(String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init))
    }
}
