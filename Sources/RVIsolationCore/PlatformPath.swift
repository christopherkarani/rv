#if os(Linux)
import CRVLinux

/// What only Linux's own calls say of a path. Links are followed.
package enum PlatformPath {
    /// The source (a device, or a name such as `overlay`) and the mount point
    /// of the mount that holds `path`. Nil when either could not be read.
    package static func mount(_ path: String) -> (source: String, point: String)? {
        var number: UInt64 = 0
        guard rv_linux_mount_number(path, &number) == 0,
            case .value(let mounts) = ProcFSReader.file("/proc/self/mountinfo")
        else { return nil }
        return ProcFSParse.mount(number, mountinfo: mounts)
    }

    /// When the file or folder at `path` was made. A deleted folder's inode
    /// number goes to the next one made; this does not. Nil when it could
    /// not be read, or the file system keeps no such time.
    package static func created(_ path: String) -> (seconds: Int64, nanoseconds: UInt32)? {
        var seconds: Int64 = 0
        var nanoseconds: Int64 = 0
        guard rv_linux_created(path, &seconds, &nanoseconds) == 0 else { return nil }
        return (seconds, UInt32(nanoseconds))
    }
}
#endif
