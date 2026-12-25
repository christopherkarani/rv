import ArgumentParser
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVBoxHost
import RVMicroVMCore

/// `rv-microvm turn --box-id <id> --workspace <project> [--seat <seat>]
/// list|undo|now|log|runs|redo`, or `... -- diff|stat|preview|restore|rewind
/// <words...>`: asks
/// the project's running holder to run one ``BoxTurnCall`` in the guest
/// (`rv undo` on the Mac calls it). Never starts a holder: with no agent
/// running there is no box to rewind, and it exits
/// ``BoxTurnVerb/notRunningStatus``. Prints the guest's output; exits
/// with its status, 125 when the holder refused.
struct Turn: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "List or rewind the agent turns in a project's running box (rv undo), or say how it is now.",
        shouldDisplay: false
    )

    @Option(help: "The project's VM name.")
    var boxId: String

    @Option(help: "The project path.")
    var workspace: String

    @Option(help: "A joining agent's seat (<agent>-<n>); the main seat without it.")
    var seat: String?

    @Argument(help: "list, undo, now, log, runs, diff, stat, preview, restore, rewind or redo.")
    var verb: String

    @Argument(help: "The verb's words: a span (turn <n>, now, all), a turn number, a path.")
    var words: [String] = []

    func run() throws {
        signal(SIGPIPE, SIG_IGN)
        guard let id = BoxProjectID(boxId), workspace.hasPrefix("/"), workspace != "/",
            let call = BoxTurnCall.requested(verb, words: words), seat.map(BoxAgentSeat.isSeatName) ?? true
        else {
            report("turn takes --box-id <16-64 hex>, an absolute --workspace, an optional --seat <agent>-<n> and a verb with its words")
            throw ExitCode(MicroVMExit.usage)
        }
        throw ExitCode(BoxHolderClient(id: id).ask(.turn(project: workspace, call: call, seat: seat)))
    }
}
