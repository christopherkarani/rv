import Foundation

/// A project's micro-VM still on: an `rv-microvm hold` process with the
/// folder from its `--workspace` and the memory from its `--memory-mib`
/// (19 Dec: pid 30892 held rv-qa-box-pi's VM for 7 h after its helper was
/// gone, left on by an older rv, and doctor never said so).
public struct BoxVMHold: Equatable, Sendable {
    public var pid: Int32
    public var workspace: String?
    /// The memory the VM was given; nil when the argument is missing.
    public var memoryMiB: Int?

    public init(pid: Int32, workspace: String?, memoryMiB: Int?) {
        self.pid = pid
        self.workspace = workspace
        self.memoryMiB = memoryMiB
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
        return BoxVMHold(pid: pid, workspace: value("--workspace"), memoryMiB: value("--memory-mib").flatMap { Int($0) })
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
            return BoxVMHold.parse(pid: pid, executable: executable, arguments: launch.arguments)
        }
    }
}
#endif
