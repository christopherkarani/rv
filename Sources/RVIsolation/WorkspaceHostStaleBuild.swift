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
        guard let pid = endpoint.hostPID, pid > 1, isOwnUser(pid) else { return nil }
        var code: SecCode?
        let found = SecCodeCopyGuestWithAttributes(
            nil, [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary, [], &code)
        guard found == errSecSuccess, let code, runsHostExecutable(code) else { return nil }
        return isStaleBuild(SecCodeCheckValidity(code, [], nil)) ? pid : nil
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

    private static func isOwnUser(_ pid: Int32) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size && info.pbi_uid == getuid()
    }
}
#endif
