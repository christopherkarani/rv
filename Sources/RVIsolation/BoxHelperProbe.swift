#if os(macOS)
import Darwin
import Foundation
import RVDomain
import Security
import RVIsolationCore

/// The live reads behind `BoxHelperFacts`: this user's running
/// `rv-workspace-host` processes, each with its workspace, whether the
/// file it was launched from was replaced since, whether code signing
/// still accepts the running process, whether it is the helper this rv
/// launches, and whether anything runs under it. Read-only: nothing here
/// signals or changes a process (`BoxHelperStopper` does, after a yes).
public enum BoxHelperProbe {
    static let executableName = "rv-workspace-host"

    /// Every running helper of this user's. `unavailable` when the process
    /// list itself could not be read.
    public static func scan(expected: URL? = WorkspaceHostExecutable.currentSibling()) -> BoxHelperScan {
        let table = LibprocProcessTable()
        guard let pids = table.userProcesses() else { return .unavailable }
        let expectedPath = expected.flatMap { posixRealpath($0.path) }
        let me = getpid()
        var parents: [pid_t] = []
        var parentsComplete = true
        var helpers: [BoxHelperFacts] = []
        var unreadable = 0
        for pid in pids where pid != me {
            switch table.lookup(pid) {
            case .absent:
                continue
            case .unavailable:
                parentsComplete = false
                unreadable += 1
            case .found(let identity):
                parents.append(pid_t(bitPattern: identity.parent))
                switch read(pid, identity: identity, expectedPath: expectedPath) {
                case .helper(let facts): helpers.append(facts)
                case .other: break
                case .unknown: unreadable += 1
                }
            }
        }
        // A child under a helper is an agent (or its PTY claim) attached
        // to its box. A process rv could not read might be one: unknown.
        for index in helpers.indices {
            let hasChild = parents.contains(helpers[index].pid)
            helpers[index].attached = hasChild ? true : (parentsComplete ? false : nil)
        }
        return .scanned(helpers, unreadable: unreadable)
    }

    /// One pid, read again right before a signal.
    public static func recheck(_ pid: Int32, expected: URL?) -> BoxHelperRecheck {
        switch LibprocProcessTable().lookup(pid) {
        case .absent: return .gone
        case .unavailable: return .unknown
        case .found: break
        }
        switch scan(expected: expected) {
        case .unavailable, .notApplicable:
            return .unknown
        case .scanned(let helpers, _):
            if let found = helpers.first(where: { $0.pid == pid }) { return .found(found) }
            switch LibprocProcessTable().lookup(pid) {
            case .absent: return .gone
            case .unavailable: return .unknown
            case .found:
                // Alive, and not read as a helper: another process now, or
                // one whose path and arguments could not be read.
                return isReadableNonHelper(pid) ? .other : .unknown
            }
        }
    }

    /// The live stopper: re-reads with `recheck`, signals with `kill`.
    public static func stopper(expected: URL? = WorkspaceHostExecutable.currentSibling()) -> BoxHelperStopper {
        BoxHelperStopper(
            recheck: { recheck($0, expected: expected) },
            signal: { pid, signal in kill(pid, signal) == 0 },
            sleep: { usleep(UInt32(max(0, $0) * 1_000_000)) })
    }

    enum Read {
        case helper(BoxHelperFacts)
        case other
        case unknown
    }

    static func read(_ pid: pid_t, identity: ProcessIdentity, expectedPath: String?) -> Read {
        let running = GatewayBinaryScan.executablePath(pid)
        let launch = arguments(pid)
        let names = [running, launch?.executablePath].compactMap { $0 }.map { ($0 as NSString).lastPathComponent }
        if names.isEmpty { return .unknown }
        guard names.contains(executableName) else { return .other }
        // The path it was launched from is where an update writes the new
        // file; the kernel's own path is the fallback.
        let launchPath = launch.map(\.executablePath).flatMap { $0.hasPrefix("/") ? $0 : nil } ?? running
        return .helper(BoxHelperFacts(
            pid: pid,
            startSeconds: identity.startSeconds,
            startMicroseconds: identity.startMicroseconds,
            workspace: launch.flatMap { ProcessArguments.workspace($0.arguments) },
            executablePath: launchPath,
            replacedSinceLaunch: launchPath.flatMap {
                replaced(path: $0, startSeconds: identity.startSeconds, startMicroseconds: identity.startMicroseconds)
            },
            signatureInvalid: signatureInvalid(pid),
            otherInstall: expectedPath.flatMap { expected in
                launchPath.flatMap(posixRealpath).map { $0 != expected }
            }
        ))
    }

    private static func isReadableNonHelper(_ pid: pid_t) -> Bool {
        let running = GatewayBinaryScan.executablePath(pid)
        let launch = arguments(pid)
        let names = [running, launch?.executablePath].compactMap { $0 }.map { ($0 as NSString).lastPathComponent }
        return names.isEmpty == false && names.contains(executableName) == false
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
