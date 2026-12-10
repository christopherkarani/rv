#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Fast warm start: `rv-microvm status --image <ref>` costs a process
/// launch on every `rv claude`, to learn what the last launch already
/// learned. After a ready answer rv leaves a stamp naming the image and the
/// exact helper binary (path, size, modification time); while the stamp
/// matches and is younger than ``maximumAge``, the probe is skipped.
///
/// Only a shortcut for a check that refuses nothing: an image that went
/// away under a stamp makes the launch itself fail with the helper's own
/// reason, and a new rv (a new helper) or another image probes again.
package enum MicroVMReadyStamp {
    package static let maximumAge: TimeInterval = 12 * 3600
    static let fileName = "ready-stamp"

    /// The stamp's text for `image` run by the helper at `helper`, or nil
    /// when the helper cannot be read.
    package static func key(image: String, helper: String) -> String? {
        var info = stat()
        guard stat(helper, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        #if canImport(Darwin)
        let modified = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        #else
        let modified = Int64(info.st_mtim.tv_sec) * 1_000_000_000 + Int64(info.st_mtim.tv_nsec)
        #endif
        return key(image: image, helper: helper, size: Int64(info.st_size), modified: modified)
    }

    package static func key(image: String, helper: String, size: Int64, modified: Int64) -> String {
        "rv.microvm.ready.v1\n\(image)\n\(helper)\n\(size)\n\(modified)\n"
    }

    /// Whether `stored` (written `age` seconds ago) vouches for `key`.
    package static func vouches(stored: String?, age: TimeInterval, for key: String) -> Bool {
        guard let stored, stored == key else { return false }
        return age >= 0 && age < maximumAge
    }

    package static func path(stateRoot: String) -> String { "\(stateRoot)/\(fileName)" }

    package static func isFresh(_ key: String, stateRoot: String, now: Date = Date()) -> Bool {
        let file = path(stateRoot: stateRoot)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file),
            attributes[.type] as? FileAttributeType == .typeRegular,
            let modified = attributes[.modificationDate] as? Date,
            let size = attributes[.size] as? NSNumber, size.intValue <= 4096,
            let data = FileManager.default.contents(atPath: file)
        else { return false }
        return vouches(stored: String(decoding: data, as: UTF8.self), age: now.timeIntervalSince(modified), for: key)
    }

    /// Writes the stamp (owner-only). Never fails a launch.
    package static func record(_ key: String, stateRoot: String) {
        guard FileManager.default.fileExists(atPath: stateRoot) else { return }
        let target = path(stateRoot: stateRoot)
        let temporary = target + ".\(getpid()).tmp"
        guard FileManager.default.createFile(
            atPath: temporary, contents: Data(key.utf8), attributes: [.posixPermissions: 0o600])
        else { return }
        if rename(temporary, target) != 0 { unlink(temporary) }
    }

    /// Forgets the stamp: the next launch probes.
    package static func clear(stateRoot: String) {
        unlink(path(stateRoot: stateRoot))
    }
}
