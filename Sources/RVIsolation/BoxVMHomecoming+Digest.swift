#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVIsolationCore

/// Which edits a baseline's size and mtime miss. A GNU tar header keeps
/// whole seconds, so a file edited to the same length in the second it was
/// last written looks untouched, and the agent's edit would be dropped
/// without a word. The baseline therefore keeps the content's digest of
/// every file that second could still be running for: the ones written just
/// before a launch, and the ones each homecoming brought.
extension BoxVMHomecoming {
    /// A file this new when a launch is recorded gets a digest: more than
    /// the clocks of the host and its VM are apart.
    static let recentSeconds: Int64 = 10

    /// The SHA-256 of the regular file at `path`, never through a link; nil
    /// when it can't be read (its size and mtime then decide alone).
    static func digest(ofFile path: String) -> String? {
        guard let file = OwnedDescriptor(open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)) else { return nil }
        var info = stat()
        guard fstat(file.raw, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return digest(file.raw, at: 0, count: UInt64(info.st_size))
    }

    /// The SHA-256 of `member`'s bytes in the archive; nil when unreadable.
    static func digest(of member: Member, archive: Int32) -> String? {
        digest(archive, at: member.offset, count: member.stamp.size)
    }

    private static func digest(_ descriptor: Int32, at offset: UInt64, count: UInt64) -> String? {
        var hash = SHA256()
        var done: UInt64 = 0
        while done < count {
            let want = Int(min(1 << 20, count - done))
            guard let block = readBlock(descriptor, at: offset + done, count: want) else { return nil }
            hash.update(data: block)
            done += UInt64(want)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
