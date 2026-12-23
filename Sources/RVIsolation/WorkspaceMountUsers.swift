#if os(macOS)
import Darwin
import Foundation
import enum RVDomain.PathText
import RVIsolationCore

/// Which of this user's processes stand in a mounted volume: a working
/// folder or an open file on it. A volume someone is still in must not be
/// detached behind their back, because a detach that falls back to force
/// leaves a shell with a folder that no longer exists anywhere.
enum WorkspaceMountUsers {
    /// The device a mount point's volume is on, or nil when `path` is not
    /// the root of a volume other than its parent's.
    static func mountedDevice(_ path: String) -> dev_t? {
        var own = stat()
        var parent = stat()
        let above = PathText.deletingLastComponent(path)
        guard stat(path, &own) == 0, stat(above.isEmpty ? "/" : above, &parent) == 0,
            own.st_dev != parent.st_dev
        else { return nil }
        return own.st_dev
    }

    /// This user's processes, other than this one, whose working folder or
    /// an open file is on `device`. Nil when the process list cannot be read.
    /// A process that exits or cannot be read mid-scan holds nothing.
    static func processes(on device: dev_t) -> [pid_t]? {
        guard let pids = LibprocProcessTable().userProcesses() else { return nil }
        let me = getpid()
        return pids.filter { $0 != me && (workingFolderIs(on: device, $0) || holdsFile(on: device, $0)) }
    }

    private static func workingFolderIs(on device: dev_t, _ pid: pid_t) -> Bool {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return false }
        return dev_t(bitPattern: info.pvi_cdir.vip_vi.vi_stat.vst_dev) == device
    }

    private static func holdsFile(on device: dev_t, _ pid: pid_t) -> Bool {
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return false }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 16)
        let filled = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard filled > 0 else { return false }
        for fd in fds.prefix(Int(filled) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var vnode = vnode_fdinfo()
            let size = Int32(MemoryLayout<vnode_fdinfo>.stride)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEINFO, &vnode, size) == size else { continue }
            if dev_t(bitPattern: vnode.pvi.vi_stat.vst_dev) == device { return true }
        }
        return false
    }
}
#endif
