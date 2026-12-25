import Foundation
import RVDomain
import RVIsolation
import RVPolicy
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

extension BoxAgentFrontDoor {
    /// Item 4: a project whose box copy (after the skipped build folders)
    /// is over ``BoxLargeCopy/warnBytes`` is said with its size before the
    /// copy, and asked about once at a terminal (default yes). A yes is
    /// kept per project, so later starts only say it. A no stops here,
    /// before anything is copied.
    static func confirmLargeCopy(project: String, agent: String, home: HomeDirectory) throws {
        let configDirectory = RVPolicyPaths.configDirectory(home: home)
        let size = BoxCopySize.measure(project)
        let decision = BoxLargeCopy.decide(
            size, isTerminal: isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1,
            acceptedBytes: BoxLargeCopy.acceptedBytes(configDirectory: configDirectory, project: project))
        switch decision {
        case .proceed:
            return
        case .warn(let line):
            FileHandle.standardError.write(Data((line + "\n").utf8))
        case .ask(let warning, let question):
            FileHandle.standardError.write(Data((warning + "\n" + question).utf8))
            guard BoxLargeCopy.accepts(readLine()) else {
                try BoxRun.refuse(BoxRefusal(
                    why: "Not started: you chose not to copy this \(BoxLargeCopy.shown(size.bytes)) project into a box.",
                    fix: "move big files the agent doesn't need out of the folder, then run rv \(agent) again"))
            }
            BoxLargeCopy.recordAccepted(size, configDirectory: configDirectory, project: project)
        }
    }
}
