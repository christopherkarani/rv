import ArgumentParser
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVBoxHost
import RVMicroVMCore

/// `rv-microvm sign-out --box-id <id>`: has the project's running box remove
/// Claude's login (`rv auth claude logout` calls it before it deletes the
/// disk the login is on). Never starts a box: with none running it exits
/// ``BoxTurnVerb/notRunningStatus``. 0 says that the login is gone from the
/// box; anything else says nothing.
struct SignOut: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sign-out", abstract: "Remove Claude's login from a project's running box (rv auth claude logout).",
        shouldDisplay: false
    )

    @Option(help: "The project's VM name.")
    var boxId: String

    func run() throws {
        signal(SIGPIPE, SIG_IGN)
        guard let id = BoxProjectID(boxId) else {
            report("sign-out takes --box-id <16-64 hex>")
            throw ExitCode(MicroVMExit.usage)
        }
        throw ExitCode(BoxHolderClient(id: id).ask(.signOut))
    }
}
