#if os(macOS) || os(Linux)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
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
        let table = HostProcessTable.make()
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
        switch HostProcessTable.make().lookup(pid) {
        case .absent: return .gone
        case .unavailable: return .unknown
        case .found: break
        }
        switch scan(expected: expected) {
        case .unavailable, .notApplicable:
            return .unknown
        case .scanned(let helpers, _):
            if let found = helpers.first(where: { $0.pid == pid }) { return .found(found) }
            switch HostProcessTable.make().lookup(pid) {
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

    /// What a process runs, as this system says it.
    struct Program {
        /// Every name its file has.
        var names: [String]
        /// The file it runs.
        var running: String?
        /// Where it was launched from: an update writes the new file there.
        var launched: String?
        /// Nil when they could not be read.
        var arguments: [String]?
        /// In seconds since 1970; nil when it could not be read.
        var startedAt: UInt64?
    }

    static func read(_ pid: pid_t, identity: ProcessIdentity, expectedPath: String?) -> Read {
        guard let program = program(pid, identity: identity) else { return .unknown }
        guard program.names.contains(executableName) else { return .other }
        return .helper(BoxHelperFacts(
            pid: pid,
            startSeconds: program.startedAt ?? identity.startSeconds,
            startMicroseconds: identity.startMicroseconds,
            workspace: program.arguments.flatMap(ProcessArguments.workspace),
            executablePath: program.launched,
            replacedSinceLaunch: isReplaced(pid, program, identity: identity),
            signatureInvalid: signatureInvalid(pid),
            otherInstall: expectedPath.flatMap { expected in
                program.launched.flatMap(posixRealpath).map { $0 != expected }
            }
        ))
    }

    private static func isReadableNonHelper(_ pid: pid_t) -> Bool {
        guard case .found(let identity) = HostProcessTable.make().lookup(pid),
            let program = program(pid, identity: identity)
        else { return false }
        return program.names.contains(executableName) == false
    }
}
#endif

