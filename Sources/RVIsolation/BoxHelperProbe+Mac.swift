#if os(macOS)
import Darwin
import Foundation
import RVIsolationCore
import Security

/// macOS: libproc, the process's own argument block, and code signing.
extension BoxHelperProbe {
    static func program(_ pid: pid_t, identity: ProcessIdentity) -> Program? {
        let running = GatewayBinaryScan.executablePath(pid)
        let launch = arguments(pid)
        guard running != nil || launch != nil else { return nil }
        // The path it was launched from is where an update writes the new
        // file; the kernel's own path is the fallback.
        let launched = launch.map(\.executablePath).flatMap { $0.hasPrefix("/") ? $0 : nil } ?? running
        return Program(
            names: [running, launch?.executablePath].compactMap { $0 }.map { ($0 as NSString).lastPathComponent },
            running: running ?? launch?.executablePath,
            launched: launched,
            arguments: launch?.arguments,
            startedAt: identity.startSeconds)
    }

    static func isReplaced(_ pid: pid_t, _ program: Program, identity: ProcessIdentity) -> Bool? {
        program.launched.flatMap {
            replaced(path: $0, startSeconds: identity.startSeconds, startMicroseconds: identity.startMicroseconds)
        }
    }

    /// `sysctl(KERN_PROCARGS2)`, parsed; nil when unreadable.
    static func arguments(_ pid: pid_t) -> ProcessArguments.Parsed? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0, size <= 1 << 22 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return ProcessArguments.parse(Array(buffer.prefix(size)))
    }

    /// The file at `path` was born after the process started (an update
    /// put a new file there), or is gone. Nil when it could not be read.
    static func replaced(path: String, startSeconds: UInt64, startMicroseconds: UInt64) -> Bool? {
        var info = stat()
        guard stat(path, &info) == 0 else { return errno == ENOENT ? true : nil }
        let born = info.st_birthtimespec
        let bornSeconds = UInt64(clamping: born.tv_sec)
        let bornMicroseconds = UInt64(clamping: born.tv_nsec / 1000)
        return (bornSeconds, bornMicroseconds) > (startSeconds, startMicroseconds)
    }

    /// Code signing's own check of the running process, as
    /// `codesign --verify +<pid>` runs it. True only for the answers that
    /// mean the running code or its file is no longer what was signed;
    /// any other failure is unknown.
    static func signatureInvalid(_ pid: pid_t) -> Bool? {
        var code: SecCode?
        let attributes = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else {
            return nil
        }
        let status = SecCodeCheckValidity(code, [], nil)
        if status == errSecSuccess { return false }
        return definitelyInvalid.contains(status) ? true : nil
    }

    static let definitelyInvalid: Set<OSStatus> = [
        errSecCSSignatureFailed,  // "code or signature have been modified"
        errSecCSStaticCodeChanged,  // the file on disk is not the running code
        errSecCSGuestInvalid,  // the kernel revoked the process's validity
        errSecCSSignatureInvalid,
        errSecCSUnsigned,
    ]
}
#endif
