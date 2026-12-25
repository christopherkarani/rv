#if os(Linux)
import Foundation
import Glibc
import RVIsolationCore

/// Linux: all of it from `/proc`.
extension BoxHelperProbe {
    /// Nil too for a program whose file the kernel won't name while it calls
    /// itself one of rv's: rv can't tell what it is.
    static func program(_ pid: pid_t, identity _: ProcessIdentity) -> Program? {
        guard let found = ProcFSProcessTable().program(pid) else { return nil }
        let called = (found.arguments.first.map { $0 as NSString })?.lastPathComponent ?? ""
        if found.path == nil, [executableName, BoxVMHold.executableName].contains(called) { return nil }
        return Program(
            names: [found.path.map { ($0 as NSString).lastPathComponent } ?? called],
            running: found.path, launched: found.path, arguments: found.arguments, startedAt: found.startedAt)
    }

    static func isReplaced(_ pid: pid_t, _ program: Program, identity _: ProcessIdentity) -> Bool? {
        program.launched.flatMap { ProcFSProcessTable().isReplaced($0, runBy: pid) }
    }

    /// Linux signs no programs. `isReplaced` compares the file itself.
    static func signatureInvalid(_: pid_t) -> Bool? { false }
}
#endif
