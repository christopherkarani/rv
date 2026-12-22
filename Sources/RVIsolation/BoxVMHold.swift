import Foundation
import RVDomain
import RVIsolationCore

/// A project's micro-VM still on: an `rv-microvm hold` process with the
/// folder from its `--workspace` and the memory from its `--memory-mib`
/// (19 Dec: pid 30892 held rv-qa-box-pi's VM for 7 h after its helper was
/// gone, left on by an older rv, and doctor never said so).
public struct BoxVMHold: Equatable, Sendable {
    public var pid: Int32
    public var workspace: String?
    /// The memory the VM was given; nil when the argument is missing.
    public var memoryMiB: Int?
    /// Its `--root` (rv's micro-VM state directory).
    public var root: String?
    /// The holder's own seat list says nobody is in it: true only when
    /// `seats.json` is readable, names this holder's pid and has no seat.
    /// Nil when unknown (no list, another schema, another holder).
    public var empty: Bool?
    /// When the holder started (seconds since 1970); nil when unread.
    public var startSeconds: UInt64?
    /// Its `rv-microvm` file was replaced since it started: an earlier rv
    /// runs it (one that sleeps an idle VM and stops it after a day). Nil
    /// when unread.
    public var olderRv: Bool?

    public init(
        pid: Int32, workspace: String?, memoryMiB: Int?, root: String? = nil, empty: Bool? = nil,
        startSeconds: UInt64? = nil, olderRv: Bool? = nil
    ) {
        self.pid = pid
        self.workspace = workspace
        self.memoryMiB = memoryMiB
        self.root = root
        self.empty = empty
        self.startSeconds = startSeconds
        self.olderRv = olderRv
    }

    /// What the holder's `seats.json` says about this hold, by the rule of
    /// `empty`. Nil when unknown.
    static func seatsEmpty(root: String?, workspace: String?, pid: Int32) -> Bool? {
        guard let root, let workspace, let id = BoxProjectIdentity.id(forCanonicalProject: workspace) else { return nil }
        let layout = BoxProjectVMLayout(stateRoot: root, project: id)
        guard let data = BoxFileRead.contents(layout.seatRoster, limit: 1 << 20),
              let roster = try? JSONDecoder().decode(BoxSeatRoster.self, from: data),
              roster.schema == 1, roster.holderPID == pid
        else { return nil }
        return roster.seats.isEmpty
    }

    static let executableName = "rv-microvm"

    /// A hold from its executable and argv, or nil for any other process
    /// (`rv-microvm prepare`, `run`, another program).
    public static func parse(pid: Int32, executable: String, arguments: [String]) -> BoxVMHold? {
        guard (executable as NSString).lastPathComponent == executableName,
              arguments.prefix(2).contains("hold")
        else { return nil }
        func value(_ flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
            let value = arguments[index + 1]
            return value.isEmpty ? nil : value
        }
        return BoxVMHold(
            pid: pid, workspace: value("--workspace"), memoryMiB: value("--memory-mib").flatMap { Int($0) },
            root: value("--root"))
    }
}

#if os(macOS)
extension BoxHelperProbe {
    /// This user's running micro-VM holds; nil when the process list
    /// could not be read. Read-only.
    public static func vmHolds() -> [BoxVMHold]? {
        let table = LibprocProcessTable()
        guard let pids = table.userProcesses() else { return nil }
        return pids.compactMap { pid in
            guard let launch = arguments(pid) else { return nil }
            let executable = GatewayBinaryScan.executablePath(pid) ?? launch.executablePath
            guard var hold = BoxVMHold.parse(pid: pid, executable: executable, arguments: launch.arguments) else { return nil }
            hold.empty = BoxVMHold.seatsEmpty(root: hold.root, workspace: hold.workspace, pid: pid)
            if case .found(let identity) = table.lookup(pid) {
                hold.startSeconds = identity.startSeconds
                let path = launch.executablePath.hasPrefix("/") ? launch.executablePath : executable
                hold.olderRv = replaced(
                    path: path, startSeconds: identity.startSeconds, startMicroseconds: identity.startMicroseconds)
            }
            return hold
        }
    }

    /// A run the box log never closed may be in `workspace`: an unclosed
    /// record for that folder with something to recover or in use, or one
    /// whose folder is gone (rv can't look, so it counts).
    static func unfinishedRun(in workspace: String) -> Bool {
        guard let directory = WorkspaceHostLocation.configurationDirectory() else { return true }
        return unfinishedRun(
            in: workspace, lifecycleLog: WorkspaceHostLocation.lifecycleLog(in: directory),
            projectExists: { FileManager.default.fileExists(atPath: $0) },
            inspect: { WorkspaceDiscovery.inspect(project: $0, configurationDirectory: directory) })
    }

    static func unfinishedRun(
        in workspace: String, lifecycleLog: URL, projectExists: (String) -> Bool, inspect: (String) -> WorkspaceAttachment
    ) -> Bool {
        func canonical(_ path: String) -> String {
            URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        }
        let target = canonical(workspace)
        return WorkspaceHosts.unclosedWorkspaces(
            lifecycleLog: lifecycleLog, projectExists: { _ in true },
            inspect: { projectExists($0) ? inspect($0) : .staleEndpoint }
        ).contains { canonical($0.project) == target }
    }

    /// Turns one hold off (doctor's one yes, or the keeper for a hold no
    /// helper and no unfinished run claims): read again first, so only
    /// the same pid, still this user's `rv-microvm hold` for `workspace`,
    /// gets SIGTERM (a hold shuts its VM down on it; the disks stay). Waits
    /// up to five seconds for it to end. True once it is gone.
    /// `askedPerson`: the person said yes to turning off a VM whose seat
    /// list rv can't read, so emptiness is not required; the helper
    /// recheck still is.
    public static func stopHold(pid: Int32, workspace: String, askedPerson: Bool = false) -> Bool {
        guard LibprocProcessTable().userProcesses()?.contains(pid) == true,
              let launch = arguments(pid),
              let hold = BoxVMHold.parse(
                  pid: pid, executable: GatewayBinaryScan.executablePath(pid) ?? launch.executablePath,
                  arguments: launch.arguments),
              hold.workspace == workspace
        else { return kill(pid, 0) != 0 && errno == ESRCH }
        // Right before the signal: still nobody in it by its own seat list,
        // and no box helper has started for that folder since the check (a
        // new run joins a VM that is already on).
        // Never a VM whose folder has a run that never finished (its
        // changes are not kept or dropped yet), and nothing at all when the
        // box log is damaged: every caller (doctor, keeper, box start).
        guard WorkspaceHosts.lifecycleLogReadable(),
              unfinishedRun(in: workspace) == false,
              askedPerson || BoxVMHold.seatsEmpty(root: hold.root, workspace: workspace, pid: pid) == true,
              case .scanned(let helpers, let unreadable) = scan(), unreadable == 0,
              helpers.allSatisfy({ $0.workspace != nil && $0.workspace != workspace })
        else { return false }
        guard kill(pid, SIGTERM) == 0 else { return errno == ESRCH }
        for _ in 0..<50 {
            if kill(pid, 0) != 0, errno == ESRCH { return true }
            usleep(100_000)
        }
        return false
    }
}
#endif
