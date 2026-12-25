#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVMicroVMCore

extension BoxHolderClient {
    /// Joins this process's stdin and stdout to the browser of `project`'s
    /// running box until either ends. Returns the status to exit with.
    package func watchBrowser(project: String) -> Int32 {
        let uid = getuid()
        guard BoxHolderMain.ownPrivateDirectory(BoxHolderPaths.directory(uid: uid)),
            let fd = connectUnix(path: BoxHolderPaths.socket(uid: uid, project: id))
        else {
            return BoxTurnVerb.notRunningStatus
        }
        defer { close(fd) }
        SocketBridge.suppressSigpipe(fd)
        guard let body = try? JSONEncoder().encode(BoxAttachRequest.browser(project: project)),
            writeAll(fd, BoxAttachFrame.request(Array(body)).encoded)
        else {
            report("the box holder closed the connection")
            return MicroVMExit.couldNotEstablish
        }
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = readSome(STDIN_FILENO, &buffer)
                if count < 0, errno == EINTR { continue }
                guard count > 0, writeAll(fd, BoxAttachFrame.stdin(Array(buffer[0..<count])).encoded) else { break }
            }
            // rv let go: the read below ends, and the box hears it.
            HostSocket.shutDown(fd)
        }
        var decoder = BoxAttachFrame.Decoder()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = readSome(fd, &buffer)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return 0 }
            decoder.feed(Array(buffer[0..<count]))
            while case .success(let decoded) = decoder.next(), let frame = decoded {
                switch frame {
                case .stdout(let bytes):
                    guard writeAll(STDOUT_FILENO, bytes) else { return 0 }
                case .refused(let bytes):
                    let line = String(decoding: bytes, as: UTF8.self)
                    report(line)
                    return line == BoxBrowser.missingLine ? BoxBrowser.missingStatus : MicroVMExit.couldNotEstablish
                case .exit:
                    return 0
                default:
                    break
                }
            }
        }
    }
}
