#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A process as one read of the kernel's table saw it. The start time is
/// what a reused pid changes: libproc's `pbi_start_tv*` on macOS; on Linux
/// `/proc/<pid>/stat` field 22 (clock ticks after boot) as seconds and
/// microseconds. The field types are libproc's, so the macOS comparisons
/// read exactly as they did against `proc_bsdinfo`.
package struct ProcessIdentity: Equatable, Sendable {
    package var pid: UInt32
    package var parent: UInt32
    package var group: UInt32
    package var startSeconds: UInt64
    package var startMicroseconds: UInt64

    /// Whether `other` is this process, still with the same parent: the
    /// same pid, start time and parent. The group is not compared: a
    /// process may move itself (`setpgid`) and is the same process after.
    package func isSameProcess(as other: ProcessIdentity) -> Bool {
        pid == other.pid && parent == other.parent && startSeconds == other.startSeconds
            && startMicroseconds == other.startMicroseconds
    }
}

/// One lookup. `absent` is a process that is gone (skip it); `unavailable`
/// is a kernel that would not answer (the caller cannot tell).
package enum ProcessLookup: Equatable, Sendable {
    case found(ProcessIdentity)
    case absent
    case unavailable
}

/// What the kernel says a process runs.
package enum ProcessExecutable: Equatable, Sendable {
    /// macOS: `proc_pidpath`, the path of the process's text vnode.
    case path(String)
    /// Linux: the target `/proc/<pid>/exe` reads as, and the identity of the
    /// file it opens, which is the file the process runs even when the path
    /// now names another (a bind mount in the process's mount namespace) or
    /// nothing (` (deleted)`).
    case file(path: String, running: GatewayBinaryPin)
}

/// The kernel primitives the gateway's runtime binding reads. The scan
/// (`GatewayPeerScan`), the binary walk (`GatewayBinaryScan`) and group
/// recovery (`ProcessGroupRecovery`) are written once against this; macOS
/// answers with libproc (`LibprocProcessTable`), Linux with `/proc`
/// (`ProcFSProcessTable`). A table is used for one decision and dropped.
package protocol ProcessTable {
    func lookup(_ pid: pid_t) -> ProcessLookup
    /// The session `pid` belongs to; nil when it could not be read.
    func session(of pid: pid_t) -> pid_t?
    /// The live children of `pid`, above pid 1. Nil when they could not be listed.
    func children(of pid: pid_t) -> [pid_t]?
    /// This user's processes, above pid 1. Nil when they could not be listed.
    func userProcesses() -> [pid_t]?
    /// Whether `pid` holds the client socket of `peer`'s connection. Nil
    /// when its descriptors could not be read.
    func holdsSocket(_ pid: pid_t, _ peer: GatewayPeer) -> Bool?
    /// Nil when it could not be read.
    func executable(_ pid: pid_t) -> ProcessExecutable?
    /// How `GatewayPeerScan` reads a failed `userProcesses()`, or a session
    /// (the leader's or a listed process's) that `session(of:)` could not
    /// read, while it searches a session. The libproc scan has always read
    /// these as not in the session, and keeps doing so; `/proc` reads them
    /// as a scan that cannot tell.
    var failedListingIsEmptySession: Bool { get }
}

/// The table for this host.
package enum HostProcessTable {
    #if os(macOS)
    package static func make() -> LibprocProcessTable { LibprocProcessTable() }
    #else
    package static func make() -> ProcFSProcessTable { ProcFSProcessTable() }
    #endif
}
