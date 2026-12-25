import Foundation
import Glibc
import RVBoxHost

/// The host files behind a box's disks: sparse, for the owner alone, and
/// never read or formatted here. The box formats a blank one itself.
enum BoxDiskFiles {
    /// Room for the project's copy on its way in and for what the box
    /// changes in the image. Space it does not use costs nothing.
    static func scratchBytes(treeBytes: UInt64) -> UInt64 {
        let gibibyte: UInt64 = 1 << 30
        return (32 + treeBytes / gibibyte + 1) * gibibyte
    }

    /// Makes the disk when it is missing. One that is there keeps its size
    /// and what it holds, and must be this user's own file.
    static func make(_ path: String, bytes: UInt64) throws(SetupError) {
        var info = stat()
        // unsafe: these get paths as C strings that live for the call, and
        // lstat fills the local `info`.
        if unsafe lstat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_size > 0 else {
                throw SetupError("\(path) is not a disk file of this user")
            }
            return
        }
        guard errno == ENOENT else { throw refusal(path) }
        // Under its name only once it has its size: an empty file would read
        // as a disk that is already there.
        let staged = "\(path).new"
        try makeNew(staged, bytes: bytes)
        guard unsafe rename(staged, path) == 0 else {
            let refusal = refusal(path)
            unsafe unlink(staged)
            throw refusal
        }
    }

    /// A blank disk in place of whatever has that name.
    static func makeNew(_ path: String, bytes: UInt64) throws(SetupError) {
        // unsafe: both get the path as a C string that lives for the call.
        if unsafe unlink(path) != 0, errno != ENOENT { throw refusal(path) }
        let fd = unsafe open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw refusal(path) }
        let sized = ftruncate(fd, off_t(bytes)) == 0
        let refusal = refusal(path)
        guard HostSocket.close(fd) == 0, sized else {
            unsafe unlink(path)
            throw refusal
        }
    }

    /// `path` with no link in it: under its limits Firecracker can open no
    /// other (``FirecrackerLimits/arguments(for:id:parent:)``).
    static func resolved(_ path: String) throws(SetupError) -> String {
        // unsafe: realpath's answer is this function's own, ends in NUL, and
        // is copied before the defer frees it.
        guard let resolved = unsafe realpath(path, nil) else { throw refusal(path) }
        defer { unsafe free(resolved) }
        return unsafe String(cString: resolved)
    }

    /// What a file of rv's own holds, or nil when it is not there: a plain
    /// file of this user, never through a link.
    static func smallFile(_ path: String, limit: Int = 1 << 20) throws(SetupError) -> Data? {
        // unsafe: open gets the path as a C string that lives for the call.
        let fd = unsafe open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw refusal(path)
        }
        defer { HostSocket.close(fd) }
        var info = stat()
        // unsafe: fstat fills the local `info`.
        guard unsafe fstat(fd, &info) == 0 else { throw refusal(path) }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_size <= limit else {
            throw SetupError("\(path) is not a small file of this user")
        }
        guard let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: limit + 1),
            data.count <= limit
        else { throw SetupError("cannot read \(path)") }
        return data
    }

    private static func refusal(_ path: String) -> SetupError {
        SetupError("cannot use \(path): \(errorText())")
    }
}
