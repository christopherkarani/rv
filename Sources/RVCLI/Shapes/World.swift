import Foundation
import RVDomain
import RVPolicy

/// Everything a command may look at, handed in. It holds no way to print, to
/// ask the owner or to reach rvd, so a command that has only a `World` can
/// do none of them.
struct World {
    var home: HomeDirectory?
    var environment: [String: String]
    var terminal: TTYCapability
    var workspace: String
    var now: Date

    func requireHome() throws(Stop) -> HomeDirectory {
        guard let home else { throw .homeMissing }
        return home
    }

    /// A person at a terminal, outside CI: the only place rv asks the owner.
    var isOwnerTerminal: Bool { allowsInteractiveAllowOnce(terminal) }

    /// This process, or what a test installed (`CLIProcess.Context`).
    static func current() -> World {
        World(
            home: CLIProcess.home(), environment: CLIProcess.environment(), terminal: .current(),
            workspace: CLIProcess.workspacePath(), now: CLIProcess.context?.now?() ?? Date())
    }
}

extension TTYCapability {
    static func current() -> TTYCapability {
        let ci = CLIProcess.environment()["CI"].map { $0.isEmpty == false && $0 != "0" && $0 != "false" } ?? false
        return TTYCapability(stdinIsTTY: CLIProcess.stdinIsTTY(), stdoutIsTTY: CLIProcess.stdoutIsTTY(), ci: ci)
    }
}
