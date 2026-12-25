#if os(macOS)
import Darwin
import Foundation
import Security

/// Whether the live workspace host is a build an rv update has since
/// replaced on disk. Such a host keeps running and holding its project,
/// and this rv refuses it because its code no longer matches its file
/// (errSecCSStaticCodeChanged).
///
/// Wording only: a stale verdict never makes the host trusted, and
/// nothing here signals the process. Any other outcome (no pid, another
/// user's process, another program, any other signature status) is "not
/// known stale", which keeps the caller's usual refusal.
package enum WorkspaceHostStaleBuild {
    static let hostExecutableName = "rv-workspace-host"

    /// The endpoint's host pid when that process is a replaced build.
    package static func stalePID(of endpoint: WorkspaceEndpoint) -> Int32? {
        guard let pid = endpoint.hostPID, pid > 1, let info = bsdInfo(pid), info.pbi_uid == getuid() else {
            return nil
        }
        if signatureSaysReplaced(pid) { return pid }
        // Once an update renames a new build over the file, Security may no
        // longer find the running code by pid (seen on macOS 26 CI runners).
        // The kernel still maps the old file: a host whose own name is
        // rv-workspace-host running from a file with no links left is a
        // replaced build.
        return processName(info) == hostExecutableName && runsUnlinkedFile(pid) ? pid : nil
    }

    private static func signatureSaysReplaced(_ pid: Int32) -> Bool {
        var code: SecCode?
        let found = SecCodeCopyGuestWithAttributes(
            nil, [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary, [], &code)
        guard found == errSecSuccess, let code, runsHostExecutable(code) else { return false }
        return isStaleBuild(SecCodeCheckValidity(code, [], nil))
    }

    /// Whether any file the process maps has no links left. Walks its
    /// regions (`PROC_PIDREGIONPATHINFO`), at most `maxRegions`; anything
    /// unreadable is "no".
    static func runsUnlinkedFile(_ pid: Int32, maxRegions: Int = 8192) -> Bool {
        var address: UInt64 = 0
        let size = Int32(MemoryLayout<proc_regionwithpathinfo>.stride)
        for _ in 0..<maxRegions {
            var region = proc_regionwithpathinfo()
            guard proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, address, &region, size) == size else { return false }
            let file = region.prp_vip.vip_vi.vi_stat
            if file.vst_ino != 0, file.vst_nlink == 0 { return true }
            let next = region.prp_prinfo.pri_address &+ region.prp_prinfo.pri_size
            guard next > address else { return false }
            address = next
        }
        return false
    }

    /// The name the kernel gave the process at exec (`pbi_name`, up to 32
    /// bytes, so `rv-workspace-host` whole).
    private static func processName(_ info: proc_bsdinfo) -> String {
        withUnsafeBytes(of: info.pbi_name) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    /// Only "the code on disk does not match what is running" counts.
    static func isStaleBuild(_ status: OSStatus) -> Bool {
        status == errSecCSStaticCodeChanged
    }

    private static func runsHostExecutable(_ code: SecCode) -> Bool {
        var staticCode: SecStaticCode?
        var path: CFURL?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyPath(staticCode, [], &path) == errSecSuccess, let path else { return false }
        return (path as URL).lastPathComponent == hostExecutableName
    }

    private static func bsdInfo(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }
}
#endif

#if os(Linux)
import Foundation
import RVIsolationCore

/// Whether the live workspace host is a build an rv update has since
/// replaced on disk. rv refuses such a host, because its file is not the
/// installed one (`LinuxPeerIdentity`). Wording only, as on the Mac: nothing
/// is trusted or stopped because of it.
package enum WorkspaceHostStaleBuild {
    static let hostExecutableName = "rv-workspace-host"

    /// The endpoint's host pid when that process is a replaced build.
    package static func stalePID(of endpoint: WorkspaceEndpoint) -> Int32? {
        let table = HostProcessTable.make()
        guard let pid = endpoint.hostPID, pid > 1, table.isOwnUser(pid),
            case .file(let path, _) = table.executable(pid),
            path.hasSuffix("/" + hostExecutableName + ProcFSParse.deletedSuffix)
        else { return nil }
        return pid
    }
}
#endif
