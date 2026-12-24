#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVMicroVMCore

/// Asks a project's running holder to run one ``BoxTurnCall`` in the guest
/// and prints its answer (`rv-microvm turn`, which `rv undo` calls). Never
/// starts a holder.
package struct BoxTurnClient {
    let project: String
    let id: BoxProjectID

    package init(project: String, id: BoxProjectID) {
        self.project = project
        self.id = id
    }

    /// The guest's status; ``BoxTurnVerb/notRunningStatus`` with no holder,
    /// 125 when the holder refused.
    package func run(_ call: BoxTurnCall, seat: String?) -> Int32 {
        let uid = getuid()
        guard BoxHolderMain.ownPrivateDirectory(BoxHolderPaths.directory(uid: uid)),
            let fd = connectUnix(path: BoxHolderPaths.socket(uid: uid, project: id))
        else { return BoxTurnVerb.notRunningStatus }
        defer { close(fd) }
        SocketBridge.suppressSigpipe(fd)
        guard let body = try? JSONEncoder().encode(BoxAttachRequest.turn(project: project, call: call, seat: seat)),
            writeAll(fd, BoxAttachFrame.request(Array(body)).encoded)
        else {
            report("the box holder closed the connection")
            return MicroVMExit.couldNotEstablish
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
                    return MicroVMExit.couldNotEstablish
                case .exit(let status):
                    return status
                default:
                    break
                }
            }
        }
        // The holder went away without an exit: whether the guest finished
        // is unknown, so this is not a success.
        report("the box holder ended before the guest answered")
        return MicroVMExit.couldNotEstablish
    }
}
