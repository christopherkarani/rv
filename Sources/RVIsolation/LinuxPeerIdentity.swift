#if os(Linux)
import CRVLinux
import Foundation
import Glibc
import RVIsolationCore

/// Which of rv's programs is at the other end of a Unix socket.
///
/// The kernel says which process connected (or began to listen) and which
/// file that process runs. The file has to be the very one that is installed
/// beside this program under one of rv's names. A path would not do: a
/// process can mount another file over it for itself alone.
///
/// It tells programs apart, not people or intentions: another program of the
/// same user can always start rv itself, or load code into it.
struct LinuxPeerIdentity {
    /// Where rv's programs are.
    var folder: String
    var user: uid_t = getuid()

    /// rv's programs that may talk to a workspace host, and as what. `rv` is
    /// the front door that becomes `rv-cli`, and the whole command line
    /// where rv is built from source.
    static let programs: KeyValuePairs<String, TrustedRVComponentRole> = [
        "rv-cli": .cli, "rv": .cli, "rvd": .service, "rv-workspace-host": .workspaceHost,
    ]

    /// Beside the program that is running, whether or not an update has
    /// replaced it since.
    static func installed() -> LinuxPeerIdentity? {
        guard case .file(let path, _) = HostProcessTable.make().executable(getpid()),
            let end = path.lastIndex(of: "/")
        else { return nil }
        return LinuxPeerIdentity(folder: String(path[..<end]))
    }

    /// Nil when the peer is another user's, has ended, or can't be read. A
    /// peer that runs anything but rv's own programs has no role, which lets
    /// it do nothing.
    func evidence(_ socket: Int32) -> PlatformPeerEvidence? {
        guard let peer = PlatformCalls.peer(socket), peer.user == user,
            let process = OwnedDescriptor(rv_linux_peer_process(socket)),
            case .file(let path, let running) = HostProcessTable.make().executable(peer.process),
            // The process that connected still has its pid, so it had it
            // while its file was read.
            Self.isRunning(process)
        else { return nil }
        let program = Self.programs.first { GatewayBinaryPin.identity("\(folder)/\($0.key)")?.sameFile(running) == true }
        return PlatformPeerEvidence(
            processID: peer.process, effectiveUserID: peer.user, auditToken: nil,
            codeIdentity: .linuxProgram(program?.key, path: path), componentRole: program?.value)
    }

    /// A process descriptor is readable once the process has ended.
    private static func isRunning(_ process: borrowing OwnedDescriptor) -> Bool {
        var ended = pollfd(fd: process.raw, events: Int16(POLLIN), revents: 0)
        while true {
            let count = poll(&ended, 1, 0)
            if count < 0, errno == EINTR { continue }
            return count == 0
        }
    }
}

extension PeerCodeIdentity {
    /// A program on Linux, where nothing is signed: one of rv's by name, or
    /// nil for any other. `path` is what the kernel shows, for messages only.
    static func linuxProgram(_ name: String?, path: String) -> PeerCodeIdentity {
        PeerCodeIdentity(
            identifier: name ?? "not-an-rv-program", teamIdentifier: nil, cdHash: Data(), executablePath: path,
            isAdHoc: false, hardenedRuntime: false, injectionExceptions: [])
    }
}
#endif
