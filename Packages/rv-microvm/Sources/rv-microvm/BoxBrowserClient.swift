import ArgumentParser
import Darwin
import Foundation
import RVMicroVMCore

/// `rv-microvm browser --box-id <id> --workspace <project>`: joins the
/// project's running holder to its box's browser (`rv browser` on the Mac
/// runs it). Stdin and stdout carry ``BoxBrowser``'s JSON lines, one per
/// message, until stdin ends or the box stops. Never starts a holder:
/// with no agent running it exits ``BoxTurnVerb/notRunningStatus``.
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
        let uid = getuid()
        guard BoxHolderMain.ownPrivateDirectory(BoxHolderPaths.directory(uid: uid)),
            let fd = connectUnix(path: BoxHolderPaths.socket(uid: uid, project: id))
        else {
            throw ExitCode(BoxTurnVerb.notRunningStatus)
        }
        defer { close(fd) }
        SocketBridge.suppressSigpipe(fd)
        guard let body = try? JSONEncoder().encode(BoxAttachRequest.browser(project: workspace)),
            writeAll(fd, BoxAttachFrame.request(Array(body)).encoded)
        else {
            report("the box holder closed the connection")
            throw ExitCode(MicroVMExit.couldNotEstablish)
        }
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = buffer.withUnsafeMutableBytes { read(STDIN_FILENO, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR { continue }
                guard count > 0, writeAll(fd, BoxAttachFrame.stdin(Array(buffer[0..<count])).encoded) else { break }
            }
            // rv let go: the read below ends, and the box hears it.
            _ = shutdown(fd, SHUT_RDWR)
        }
        var decoder = BoxAttachFrame.Decoder()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return }
            decoder.feed(Array(buffer[0..<count]))
            while case .success(let decoded) = decoder.next(), let frame = decoded {
                switch frame {
                case .stdout(let bytes):
                    guard writeAll(STDOUT_FILENO, bytes) else { return }
                case .refused(let bytes):
                    let line = String(decoding: bytes, as: UTF8.self)
                    report(line)
                    throw ExitCode(line == BoxBrowser.missingLine ? BoxBrowser.missingStatus : MicroVMExit.couldNotEstablish)
                case .exit:
                    return
                default:
                    break
                }
            }
        }
    }
}
