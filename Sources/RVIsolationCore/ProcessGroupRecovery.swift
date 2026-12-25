import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Start time and process-group id captured from the kernel after spawn.
/// These value types are platform-independent: the journal stage machine
/// (`WorkspaceSessionLifecycle`) narrows recorded groups on every platform.
package struct ProcessGroupFact: Equatable, Sendable {
    package var pgid: ValidatedPGID
    package var startSeconds: Int64
    package var startMicroseconds: Int64
}

/// A process-group id that is safe to signal. `kill(-pgid, …)` with
/// `pgid <= 1` would hit init's group or the caller's own, so only ids
/// above 1 become values of this type. Construction is the check: code
/// holding a `ValidatedPGID` needs no further guard before `killpg`.
package struct ValidatedPGID: Sendable, Equatable, Hashable {
    package let rawValue: Int32

    package init?(_ rawValue: Int32) {
        guard rawValue > 1 else { return nil }
        self.rawValue = rawValue
    }
}

/// Durable process-group identity. A bare PGID is not enough to signal.
package struct RecordedProcessGroup: Equatable, Sendable {
    /// Owning runtime session. Provenance carried from the lifecycle log so
    /// recovery can attribute the group; `prove` intentionally does not read
    /// it. The signal decision rests on kernel identity (the pgid plus the
    /// leader's start time), which a reused pgid cannot spoof: a record
    /// naming a live group names that group no matter which runtime label
    /// it carries.
    package var runtime: UUID
    package var pgid: ValidatedPGID
    var startSeconds: Int64
    var startMicroseconds: Int64
    /// The boot the start time counts from (`HostBoot.id`), nil where it is a
    /// time of day.
    var boot: String?

    package init(
        runtime: UUID, pgid: ValidatedPGID, startSeconds: Int64, startMicroseconds: Int64,
        boot: String? = HostBoot.id
    ) {
        self.runtime = runtime
        self.pgid = pgid
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
        self.boot = boot
    }
}

/// Which run of the machine this is. Linux gives a process's start as time
/// since boot, so one written down says nothing after a restart without it.
/// macOS gives the time of day, and there `id` is nil.
package enum HostBoot {
    package static let id: String? = {
        #if os(Linux)
        guard case .value(let bytes) = ProcFSReader.file("/proc/sys/kernel/random/boot_id") else { return nil }
        return UUID(uuidString: String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .newlines))?.uuidString
        #else
        return nil
        #endif
    }()
}

package enum ProcessGroupStop: Error, Equatable, Sendable {
    /// The kernel did not answer. Do not signal.
    case queryFailed
    /// The recorded identity is not a process group RV may signal.
    case refusedIdentity
}

/// Proves a recorded process group still belongs to a workspace, then signals it.
///
/// A reused PGID has a different start time. That process is left alone.
package enum ProcessGroupRecovery {
    package static func capture(pid: pid_t) -> ProcessGroupFact? {
        capture(pid: pid, in: HostProcessTable.make())
    }

    package static func capture(pid: pid_t, in table: some ProcessTable) -> ProcessGroupFact? {
        guard let pgid = ValidatedPGID(pid) else { return nil }
        switch table.lookup(pid) {
        case .found(let info):
            // A start time that does not fit is not one this records.
            guard info.pid == UInt32(pid), info.group == UInt32(pid),
                let seconds = Int64(exactly: info.startSeconds),
                let microseconds = Int64(exactly: info.startMicroseconds)
            else { return nil }
            return ProcessGroupFact(pgid: pgid, startSeconds: seconds, startMicroseconds: microseconds)
        case .absent, .unavailable:
            return nil
        }
    }

    /// Signals `-pgid` only while the leader's start time still matches.
    package static func terminate(
        _ group: RecordedProcessGroup
    ) -> Result<Void, ProcessGroupStop> {
        let table = HostProcessTable.make()
        // No pgid guard: `ValidatedPGID` admits only signallable ids.
        for _ in 0..<50 {
            switch prove(group, in: table) {
            case .absent:
                return .success(())
            case .queryFailed:
                return .failure(.queryFailed)
            case .refusedIdentity:
                return .failure(.refusedIdentity)
            case .owned:
                stop(group, in: table)
            }
            usleep(10_000)
        }
        switch prove(group, in: table) {
        case .absent:
            return .success(())
        case .queryFailed:
            return .failure(.queryFailed)
        case .owned, .refusedIdentity:
            return .failure(.queryFailed)
        }
    }

    /// Gives a leader that ends its own programs the time to do it.
    package static func waitForEnd(_ group: RecordedProcessGroup, limit: TimeInterval) {
        let table = HostProcessTable.make()
        let deadline = Date().addingTimeInterval(limit)
        while prove(group, in: table) == .owned, Date() < deadline { usleep(20_000) }
    }

    private enum Proof: Equatable {
        case owned
        case absent
        case queryFailed
        case refusedIdentity
    }

    private static func prove(_ group: RecordedProcessGroup, in table: some ProcessTable) -> Proof {
        switch table.lookup(group.pgid.rawValue) {
        case .absent:
            return .absent
        case .unavailable:
            return .queryFailed
        case .found(let info):
            guard info.pid == UInt32(group.pgid.rawValue) else { return .queryFailed }
            let sameStart = Int64(exactly: info.startSeconds) == group.startSeconds
                && Int64(exactly: info.startMicroseconds) == group.startMicroseconds
            if sameStart == false {
                return .absent
            }
            // The same moment after another boot is another process. A record
            // that doesn't say which boot proves nothing.
            guard group.boot == HostBoot.id else {
                return group.boot == nil || HostBoot.id == nil ? .refusedIdentity : .absent
            }
            guard info.group == UInt32(group.pgid.rawValue) else { return .refusedIdentity }
            return .owned
        }
    }

    /// Called right after `prove` said `owned`.
    private static func stop(_ group: RecordedProcessGroup, in table: some ProcessTable) {
        let pgid = group.pgid.rawValue
        #if os(Linux)
        // A pidfd names one process, so a pid recycled after the proof is not
        // signalled through it. It is opened and the group proved again: a
        // match means it is the leader. The leader dies first; dead and
        // unreaped it keeps its pid, so `-pgid` is still its group. Without
        // pidfds (kernel before 5.3, glibc before 2.36, a seccomp filter)
        // this is the identity-checked `kill` macOS uses.
        switch PidFD.open(pgid) {
        case .gone:
            return  // the next proof sees it
        case .unsupported:
            break
        case .descriptor(let descriptor):
            defer { close(descriptor) }
            guard prove(group, in: table) == .owned else { return }
            _ = PidFD.signal(descriptor, SIGKILL)
        }
        #endif
        _ = kill(-pgid, SIGKILL)
    }

    #if os(macOS)
    package enum Lookup {
        case found(proc_bsdinfo)
        case absent
        case unavailable
    }

    package static func lookup(_ pid: pid_t) -> Lookup {
        var info = proc_bsdinfo()
        errno = 0
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let wrote = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        if wrote > 0 {
            return .found(info)
        }
        if errno == ESRCH {
            return .absent
        }
        return .unavailable
    }
    #endif
}

/// `pidfd_open` and `pidfd_send_signal`, looked up at run time: glibc
/// exports them from 2.36, and a kernel before 5.3 or a seccomp filter
/// refuses them with `ENOSYS`/`EPERM`. Elsewhere (macOS) the lookup finds
/// nothing and every call is `unsupported`.
package enum PidFD {
    private typealias Open = @convention(c) (pid_t, UInt32) -> Int32
    private typealias Send = @convention(c) (Int32, Int32, UnsafeMutableRawPointer?, UInt32) -> Int32

    enum Opened: Equatable {
        case descriptor(Int32)
        /// `ESRCH`: no process has the pid.
        case gone
        case unsupported
    }

    static func open(_ pid: pid_t) -> Opened {
        guard let call: Open = symbol("pidfd_open") else { return .unsupported }
        let descriptor = call(pid, 0)
        if descriptor >= 0 { return .descriptor(descriptor) }
        return errno == ESRCH ? .gone : .unsupported
    }

    static func signal(_ descriptor: Int32, _ number: Int32) -> Bool {
        guard let call: Send = symbol("pidfd_send_signal") else { return false }
        return call(descriptor, number, nil, 0) == 0
    }

    private static func symbol<Function>(_ name: String) -> Function? {
        guard let library = dlopen(nil, RTLD_NOW) else { return nil }
        defer { dlclose(library) }
        guard let address = dlsym(library, name) else { return nil }
        return unsafeBitCast(address, to: Function.self)
    }
}
