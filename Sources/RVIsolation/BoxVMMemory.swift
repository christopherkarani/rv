#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVIsolationCore
import Synchronization

/// What a box VM really holds (Lighter rv boxes item 1, approved
/// 19 Dec 2026), not the 2 GB it is allowed. On the Mac the VM runs in its own
/// `com.apple.Virtualization.VirtualMachine` process (parent launchd, same
/// user), which keeps the box's `projects/<id>/project.ext4` open; its
/// physical footprint is what `footprint` and Activity Monitor show
/// (measured: 994 MB codex, 1,253 MB pi). On Linux it is a Firecracker,
/// started with the box's `projects/<id>/boot/machine.json`. Unknown stays
/// unknown: rv never prints the allowance in its place.
public enum BoxVMMemory {
    static let vmProcessName = "com.apple.Virtualization.VirtualMachine"

    /// The box id a VM disk path names: `…/projects/<id>/project.ext4`.
    static func boxID(diskPath: String) -> String? {
        let parts = diskPath.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 3, parts[parts.count - 1] == "project.ext4", parts[parts.count - 3] == "projects"
        else { return nil }
        return BoxProjectID(String(parts[parts.count - 2]))?.rawValue
    }

    /// The box id of a Firecracker, by what it was started with.
    static func boxID(firecracker arguments: [String]) -> String? {
        guard arguments.first == "firecracker", let flag = arguments.firstIndex(of: "--config-file"),
            flag + 1 < arguments.count
        else { return nil }
        let parts = arguments[flag + 1].split(separator: "/").suffix(4)
        guard parts.count == 4, let id = parts.dropFirst().first, parts.first == "projects",
            parts.suffix(2) == ["boot", "machine.json"]
        else { return nil }
        return BoxProjectID(String(id))?.rawValue
    }

    /// The box id of a project folder, as the holder names its disks.
    static func boxID(project: String) -> String? {
        let canonical = realpath(project, nil).map { pointer -> String in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? project
        return BoxProjectIdentity.id(forCanonicalProject: canonical)?.rawValue
    }

    /// `project`'s box VM's real memory in `inUse` (from ``inUse()``).
    public static func of(_ project: String, in inUse: [String: Int]) -> Int? {
        boxID(project: project).flatMap { inUse[$0] }
    }

    /// MiB from bytes, rounded to the nearest.
    static func mebibytes(_ bytes: UInt64) -> Int { Int((bytes + (1 << 19)) >> 20) }

    #if os(Linux)
    /// Each running box VM's real memory in MiB, by box id. Empty when
    /// none could be read. Read-only.
    public static func inUse() -> [String: Int] {
        let table = ProcFSProcessTable()
        var found: [String: Int] = [:]
        for pid in table.userProcesses() ?? [] {
            guard let program = table.program(pid), let id = boxID(firecracker: program.arguments),
                let bytes = table.ownMemory(pid)
            else { continue }
            found[id, default: 0] += mebibytes(bytes)
        }
        return found
    }
    #elseif os(macOS)
    /// Each running box VM's real memory in MiB, by box id. Empty when
    /// none could be read. Read-only, about a tenth of a millisecond a VM.
    public static func inUse() -> [String: Int] {
        guard let pids = LibprocProcessTable().userProcesses() else { return [:] }
        var found: [String: Int] = [:]
        for pid in pids {
            guard let path = GatewayBinaryScan.executablePath(pid), path.hasSuffix("/" + vmProcessName),
                  let id = openDisks(pid).lazy.compactMap(boxID(diskPath:)).first,
                  let bytes = footprint(pid)
            else { continue }
            found[id, default: 0] += mebibytes(bytes)
        }
        return found
    }

    private static func footprint(_ pid: pid_t) -> UInt64? {
        var info = rusage_info_v4()
        return pidRusage(pid, RUSAGE_INFO_V4, &info) == 0 ? info.ri_phys_footprint : nil
    }

    private static func openDisks(_ pid: pid_t) -> [String] {
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 16)
        let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard filled > 0 else { return [] }
        var paths: [String] = []
        for fd in fds.prefix(Int(filled) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var vnode = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.stride)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &vnode, size) == size else { continue }
            let bytes = Mirror(reflecting: vnode.pvip.vip_path).children.lazy
                .compactMap { $0.value as? CChar }.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            let path = String(decoding: Array(bytes), as: UTF8.self)
            if path.hasSuffix("/project.ext4") { paths.append(path) }
        }
        return paths
    }
    #endif

    #if os(macOS) || os(Linux)
    /// The real memory of `project`'s box VM, or nil when it is not
    /// running or could not be read.
    public static func inUse(project: String) -> Int? {
        guard let id = boxID(project: project) else { return nil }
        return inUse()[id]
    }

    /// Reads a running box's VM every few seconds while its agent runs, so
    /// the receipt can say what stopping it gave back: once the VM stops,
    /// there is nothing left to read.
    public final class Sampler: Sendable {
        private let project: String
        private let state = Mutex<(most: Int?, stopped: Bool)>((nil, false))

        /// Reads every second for the first `quickSeconds` (a short run
        /// still gets readings once the VM is up, not only while it boots),
        /// then every `seconds`.
        public init(project: String, every seconds: Double = 15, quickSeconds: Double = 30) {
            self.project = project
            let began = Date()
            let thread = Thread { [self] in
                while state.withLock({ $0.stopped }) == false {
                    note(BoxVMMemory.inUse(project: project))
                    Thread.sleep(forTimeInterval: Date().timeIntervalSince(began) < quickSeconds ? 1 : seconds)
                }
            }
            thread.name = "rv-box-memory"
            thread.start()
        }

        private func note(_ reading: Int?) {
            guard let reading else { return }
            state.withLock { $0.most = max($0.most ?? 0, reading) }
        }

        /// The most the VM held: one last reading if it still runs, then
        /// the sampling stops. A VM's memory never goes back to macOS while
        /// it runs, so its largest reading is what stopping it gives back.
        public func finish() -> Int? {
            note(BoxVMMemory.inUse(project: project))
            return state.withLock { state in
                state.stopped = true
                return state.most
            }
        }
    }
    #endif
}

#if os(macOS)
/// `proc_pid_rusage`, whose buffer argument is the rusage struct itself
/// (libproc types it `rusage_info_t *`).
@_silgen_name("proc_pid_rusage")
private func pidRusage(_ pid: Int32, _ flavor: Int32, _ buffer: UnsafeMutableRawPointer) -> Int32
#endif
