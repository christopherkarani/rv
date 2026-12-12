import ArgumentParser
import Containerization
import Darwin
import Foundation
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
        let uid = getuid()
        guard BoxHolderMain.ownPrivateDirectory(BoxHolderPaths.directory(uid: uid)),
            let fd = connectUnix(path: BoxHolderPaths.socket(uid: uid, project: id))
        else {
            throw ExitCode(BoxTurnVerb.notRunningStatus)
        }
        defer { close(fd) }
        SocketBridge.suppressSigpipe(fd)
        guard let body = try? JSONEncoder().encode(BoxAttachRequest.turn(project: workspace, call: call, seat: seat)),
            writeAll(fd, BoxAttachFrame.request(Array(body)).encoded)
        else {
            report("the box holder closed the connection")
            throw ExitCode(MicroVMExit.couldNotEstablish)
        }
        var decoder = BoxAttachFrame.Decoder()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            decoder.feed(Array(buffer[0..<count]))
            while case .success(let decoded) = decoder.next(), let frame = decoded {
                switch frame {
                case .stdout(let bytes):
                    try? FileHandle.standardOutput.write(contentsOf: Data(bytes))
                case .stderr(let bytes):
                    try? FileHandle.standardError.write(contentsOf: Data(bytes))
                case .note(let bytes):
                    report(String(decoding: bytes, as: UTF8.self))
                case .refused(let bytes):
                    report(String(decoding: bytes, as: UTF8.self))
                    throw ExitCode(MicroVMExit.couldNotEstablish)
                case .exit(let status):
                    throw ExitCode(status)
                default:
                    break
                }
            }
        }
        // The holder went away without an exit: whether the guest finished
        // is unknown, so this is not a success.
        report("the box holder ended before the guest answered")
        throw ExitCode(MicroVMExit.couldNotEstablish)
    }
}

extension BoxMachine {
    /// What one `rv-box-turns` run printed, and its status.
    struct TurnRun: Sendable {
        var status: Int32
        var stdout: String
        var stderr: String
    }

    /// Runs `rv-box-turns <verb> <words>` in the guest as the image's user, who
    /// owns the tree and nothing of rv's, on `seat`'s record (nil: the
    /// main seat). The start checkpoint finds its seat from
    /// `workingDirectory`, the session's own. Nil when it did not start (an
    /// image from before turns has no script).
    func turn(_ call: BoxTurnCall, seat: String? = nil, workingDirectory: String = "/") async -> TurnRun? {
        var process = imageConfig.map { LinuxProcessConfiguration(from: $0) } ?? LinuxProcessConfiguration()
        process.arguments = call.guestArguments(seat: seat)
        process.workingDirectory = workingDirectory
        process.terminal = false
        let output = CapturedOutput()
        let errors = CapturedOutput()
        process.stdout = output
        process.stderr = errors
        guard let run = try? await container.exec("rv-turns-\(UInt32.random(in: 0...UInt32.max))", configuration: process)
        else { return nil }
        guard (try? await run.start()) != nil else {
            try? await run.delete()
            return nil
        }
        let status = (try? await run.wait())?.exitCode ?? 1
        try? await run.delete()
        return TurnRun(status: status, stdout: output.text, stderr: errors.text)
    }
}
