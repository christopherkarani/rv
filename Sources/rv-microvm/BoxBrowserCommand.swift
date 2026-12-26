import ArgumentParser
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVBoxHost
import RVMicroVMCore

/// `rv-microvm browser --box-id <id> --workspace <project>`: joins the
/// project's running holder to its box's browser (`rv browser` runs it).
/// Stdin and stdout carry ``BoxBrowser``'s JSON lines, one per message,
/// until stdin ends or the box stops. Never starts a holder: with no agent
/// running it exits ``BoxTurnVerb/notRunningStatus``.
struct Browser: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Carry the screen of a project's box browser (rv browser).",
        shouldDisplay: false
    )

    @Option(help: "The project's VM name.")
    var boxId: String

    @Option(help: "The project path.")
    var workspace: String

    func run() throws {
        signal(SIGPIPE, SIG_IGN)
        guard let id = BoxProjectID(boxId), workspace.hasPrefix("/"), workspace != "/" else {
            report("browser takes --box-id <16-64 hex> and an absolute --workspace")
            throw ExitCode(MicroVMExit.usage)
        }
        throw ExitCode(BoxHolderClient(id: id).watchBrowser(project: workspace))
    }
}
