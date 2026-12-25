#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVPresentation
import RVService

/// rv doctor's timed speed check (PR 4, Speed): 20 hook-shaped evaluate
/// calls for a benign command, marked `HookProbe.doctor` so rvd logs them
/// as rv's own. On a healthy rvd the 20 take well under 0.3 s.
enum DoctorSpeedCheck {
    static let count = 20
    /// Each call gets a hook's whole evaluate budget, so "near the budget"
    /// can be seen.
    static let perCallTimeoutMs = DoctorSpeedTiming.hookBudgetMs
    /// No call starts once this much time has gone: a sick rvd costs
    /// doctor a few seconds, never 20 budgets.
    static let overallBudget: Duration = .seconds(3)

    /// Sends up to `count` calls one after another through `probe` (true:
    /// rvd answered) and times each. Stops starting calls after `budget`.
    static func time(
        count: Int = count,
        budget: Duration = overallBudget,
        probe: () async -> Bool,
        clock: ContinuousClock = ContinuousClock()
    ) async -> DoctorSpeedTiming {
        let started = clock.now
        var answered: [Int] = []
        var sent = 0
        while sent < count, started.duration(to: clock.now) < budget {
            let callStarted = clock.now
            let ok = await probe()
            sent += 1
            if ok { answered.append(milliseconds(callStarted.duration(to: clock.now))) }
        }
        return DoctorSpeedTiming(answeredMs: answered, sent: sent)
    }

    static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000)
    }

    /// The live check through `client` (rv doctor's probing client).
    static func live(client: ServiceClient) async -> DoctorSpeedTiming {
        await time(probe: { await client.speedProbe(timeoutMs: perCallTimeoutMs) })
    }

    // MARK: Hook miss notes

    /// Today's notes (local calendar) as doctor shows them, and whether one
    /// is from the last hour.
    /// `observingSince`: when `rv observe on` started; a note from then on
    /// is a command that ran, not one that stopped.
    static func misses(
        _ notes: [HookMissNote], now: Date, calendar: Calendar = .current, observingSince: Date? = nil
    ) -> (today: [DoctorMiss], recent: Bool) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "HH:mm"
        let nowSeconds = Int64(now.timeIntervalSince1970)
        var today: [DoctorMiss] = []
        var recent = false
        for note in notes.sorted(by: { $0.at < $1.at }) {
            let date = Date(timeIntervalSince1970: TimeInterval(note.at))
            if note.at <= nowSeconds + 60, nowSeconds - note.at < 3_600 { recent = true }
            guard calendar.isDate(date, inSameDayAs: now) else { continue }
            let observedRun = note.reason == HookMissNote.observeRan || HookMissNote.wrapperRan.contains(note.reason)
            let ran = observedRun || observingSince.map { note.at >= Int64($0.timeIntervalSince1970) } == true
            today.append(DoctorMiss(
                time: formatter.string(from: date), kind: observedRun ? .unchecked : kind(note.kind),
                waitedMs: note.waitedMs.map(Int.init), ran: ran))
        }
        return (today, recent)
    }

    static func kind(_ kind: HookMissNote.Kind) -> DoctorMissKind {
        switch kind {
        case .slow: .slow
        case .down: .down
        case .untrusted: .untrusted
        }
    }

    /// The speed view for doctor: the timing (nil when rvd was not timed),
    /// the notes, and the rvd processes.
    static func view(
        timing: DoctorSpeedTiming?, notes: [HookMissNote], instances: DoctorRvdInstances?, now: Date,
        calendar: Calendar = .current, observingSince: Date? = nil
    ) -> DoctorSpeedView {
        let misses = misses(notes, now: now, calendar: calendar, observingSince: observingSince)
        return DoctorSpeedView(
            timing: timing, missesToday: misses.today, recentMiss: misses.recent, instances: instances)
    }
}

/// Two rvds, or a socket no rvd owns. Seams so the logic is testable on
/// any platform; the live scans read `/proc` (Linux) or `sysctl`
/// (macOS) and dial rv's own socket.
struct RvdInstanceProbe {
    /// What rv's socket says.
    enum Socket: Equatable {
        /// No socket file (macOS hooks use XPC; Linux rvd not started).
        case absent
        /// An rvd answers on it; its pid when the kernel says.
        case serving(pid: Int32?)
        /// A socket file nothing answers on.
        case stale(path: String)
    }

    /// This user's running rvd pids; nil when the scan could not run.
    var pids: () -> [Int32]?
    var socket: () -> Socket
    /// Whether `pid` is still one of this user's rvds (checked again right
    /// before it is stopped, so a reused pid is never signalled).
    var isRvd: (Int32) -> Bool
    /// Sends `signal` to `pid`; true when it was delivered.
    var signal: (Int32, Int32) -> Bool = { kill($0, $1) == 0 }
    /// Removes the socket file at `path` only if it is still a stale socket
    /// this user owns.
    var removeStaleSocket: (String) -> Bool

    /// The instances doctor shows, or nil when rv could not look.
    func instances() -> DoctorRvdInstances? {
        guard let pids = pids() else { return nil }
        switch socket() {
        case .absent:
            return DoctorRvdInstances(pids: pids)
        case .serving(let pid):
            return DoctorRvdInstances(pids: pids, servingPid: pid)
        case .stale(let path):
            return DoctorRvdInstances(pids: pids, staleSocket: path)
        }
    }

    /// Stops `pids` (SIGTERM, then SIGKILL after `grace`), each re-checked
    /// as an rvd of this user first, then removes `socket` if still stale.
    /// Returns the pids still running, and whether this removed the socket.
    func cleanup(
        stop pids: [Int32], socket: String?, grace: Duration = .seconds(1)
    ) -> (left: [Int32], removedSocket: Bool) {
        var left: [Int32] = []
        for pid in pids where isRvd(pid) {
            _ = signal(pid, SIGTERM)
            let deadline = ContinuousClock.now.advanced(by: grace)
            while isRvd(pid), ContinuousClock.now < deadline { usleep(20_000) }
            if isRvd(pid) {
                _ = signal(pid, SIGKILL)
                usleep(50_000)
            }
            if isRvd(pid) { left.append(pid) }
        }
        return (left, socket.map(removeStaleSocket) ?? false)
    }

    static func live(home: String) -> RvdInstanceProbe {
        let path = socketPath(home: home)
        return RvdInstanceProbe(
            pids: { scanRvdPids() },
            socket: { probeSocket(path) },
            isRvd: { pid in scanRvdPids()?.contains(pid) == true },
            removeStaleSocket: { candidate in
                guard case .stale = probeSocket(candidate) else { return false }
                var info = stat()
                guard lstat(candidate, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK, info.st_uid == getuid()
                else { return false }
                return unlink(candidate) == 0
            })
    }

    /// rv's socket: the one hooks dial on Linux, `~/.config/rv/evaluate.sock` on macOS.
    static func socketPath(home: String) -> String? {
        #if os(Linux)
        let xdg = getenv("XDG_RUNTIME_DIR").map { String(cString: $0) }
        return UnixSocketPath.clientSocket(xdgRuntimeDir: xdg, uid: getuid())?.url.path
        #else
        return try? UnixSocketPath.resolve(homeDirectory: home).path
        #endif
    }

    /// Dials `path`: refused means stale; an answer gives the peer's pid.
    static func probeSocket(_ path: String?) -> Socket {
        guard let path else { return .absent }
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK else { return .absent }
        #if os(Linux)
        let fd = Glibc.socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { return .serving(pid: nil) }
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return .absent }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in bytes.enumerated() { raw[index] = byte }
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            return errno == ECONNREFUSED ? .stale(path: path) : .serving(pid: nil)
        }
        return .serving(pid: peerPid(fd))
    }

    /// Whether a `/proc/<pid>/stat` line, `pid (name) state …`, is a process
    /// of that name which hasn't ended. One that ended stays listed (`Z`)
    /// until its parent asks for its exit code, and in a container without
    /// an init nobody asks.
    static func runs(_ name: String, procStat line: String) -> Bool {
        guard let open = line.firstIndex(of: "("), let close = line.lastIndex(of: ")"), open < close,
              line[line.index(after: open)..<close] == name
        else { return false }
        let state = line[line.index(after: close)...].first { $0 != " " }
        return state != nil && state != "Z" && state != "X" && state != "x"
    }

    static func peerPid(_ fd: Int32) -> Int32? {
        #if os(Linux)
        // `struct ucred { pid_t pid; uid_t uid; gid_t gid; }`.
        var credentials: (pid: Int32, uid: UInt32, gid: UInt32) = (0, 0, 0)
        var size = socklen_t(MemoryLayout<(Int32, UInt32, UInt32)>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &credentials, &size) == 0, credentials.pid > 0 else { return nil }
        return credentials.pid
        #elseif os(macOS)
        // Unverified on macOS in this change: LOCAL_PEERPID on the socket.
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 else { return nil }
        return pid
        #else
        return nil
        #endif
    }

    /// This user's processes named `rvd` that still run.
    static func scanRvdPids() -> [Int32]? {
        #if os(Linux)
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: "/proc") else { return nil }
        let uid = getuid()
        return entries.compactMap { entry -> Int32? in
            guard let pid = Int32(entry), pid != getpid() else { return nil }
            var info = stat()
            // swallow: nil is a process that went away while we looked.
            guard stat("/proc/\(entry)", &info) == 0, info.st_uid == uid,
                  let line = try? String(contentsOfFile: "/proc/\(entry)/stat", encoding: .utf8),
                  runs("rvd", procStat: line)
            else { return nil }
            return pid
        }.sorted()
        #elseif os(macOS)
        return DarwinProcessList.rvdPids()
        #else
        return nil
        #endif
    }
}

#if os(macOS)
/// Unverified on macOS in this change: this user's processes named `rvd`,
/// from `sysctl(KERN_PROC_UID)`.
enum DarwinProcessList {
    static func rvdPids() -> [Int32]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(getuid())]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        let count = size / MemoryLayout<kinfo_proc>.stride + 16
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: count)
        size = count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, u_int(mib.count), &procs, &size, nil, 0) == 0 else { return nil }
        let found = procs.prefix(size / MemoryLayout<kinfo_proc>.stride).compactMap { proc -> Int32? in
            var comm = proc.kp_proc.p_comm
            let name = withUnsafeBytes(of: &comm) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            return name == "rvd" ? proc.kp_proc.p_pid : nil
        }
        return found.sorted()
    }
}
#endif
