#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

extension OwnerOnlyFile {
    /// The last `maximumBytes` of a log that only grows, from its first
    /// whole line on: nil when the file does not exist. Held to `read`'s
    /// rules (regular, owner-owned, not group or world writable; with
    /// `confidential`, not group or world readable), and opened
    /// non-blocking so a FIFO planted at the path fails instead of hanging.
    /// A file no larger than `maximumBytes` is returned whole.
    public static func readTail(
        _ url: URL, maximumBytes: Int, confidential: Bool = false
    ) -> Result<Data?, OwnerOnlyFileError> {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT { return .success(nil) }
            if errno == ELOOP { return .failure(.unsafe("symlink")) }
            return .failure(.unreadable)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return .failure(.unreadable) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return .failure(.unsafe("not a regular file")) }
        guard info.st_uid == getuid() else { return .failure(.unsafe("owned by another user")) }
        guard (info.st_mode & 0o022) == 0 else { return .failure(.unsafe("group or world writable")) }
        if confidential, (info.st_mode & 0o044) != 0 { return .failure(.unsafe("group or world readable")) }
        let size = Int(info.st_size)
        let start = max(0, size - max(0, maximumBytes))
        var bytes = [UInt8](repeating: 0, count: size - start)
        var count = 0
        while count < bytes.count {
            let n = bytes.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return pread(fd, base + count, raw.count - count, off_t(start + count))
            }
            if n < 0, errno == EINTR { continue }
            guard n >= 0 else { return .failure(.unreadable) }
            if n == 0 { break }
            count += n
        }
        var data = Data(bytes.prefix(count))
        // A cut lands inside a line: that partial line goes.
        if start > 0 {
            guard let newline = data.firstIndex(of: UInt8(ascii: "\n")) else { return .success(Data()) }
            data = data[(newline + 1)...]
        }
        return .success(Data(data))
    }
}
