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
package struct LinuxPeerIdentity: Sendable {
    /// Where rv's programs are.
    package var folder: String
    package var user: uid_t = getuid()

    package init(folder: String, user: uid_t = getuid()) {
        self.folder = folder
        self.user = user
    }

    /// rv's programs that may talk to a workspace host, and as what. `rv` is
    /// the front door that becomes `rv-cli`, and the whole command line
    /// where rv is built from source.
    static let programs: KeyValuePairs<String, TrustedRVComponentRole> = [
        "rv-cli": .cli, "rv": .cli, "rvd": .service, "rv-workspace-host": .workspaceHost,
    ]

    /// Beside the program that is running, whether or not an update has
    /// replaced it since.
    package static func installed() -> LinuxPeerIdentity? {
        guard case .file(let path, _) = HostProcessTable.make().executable(getpid()),
            let end = path.lastIndex(of: "/")
        else { return nil }
        return LinuxPeerIdentity(folder: String(path[..<end]))
    }

    /// Nil when the peer is another user's, has ended, or can't be read. A
    /// peer that runs anything but rv's own programs has no role, which lets
    /// it do nothing.
    package func evidence(_ socket: Int32) -> PlatformPeerEvidence? {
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

    /// The peer as rvd's registry of workspace hosts keeps it.
    package func peer(_ socket: Int32, connectionID: UUID) -> AuthenticatedPeer? {
        evidence(socket).map { AuthenticatedPeer(evidence: $0, connectionID: connectionID) }
    }

    /// Whether the peer runs rv's own `program` from this folder. For rv's
    /// commands, which also run on kernels before 6.5: those can't hold the
    /// peer's process (`SO_PEERPIDFD`), so there only its file is compared.
    package func runs(_ program: String, _ socket: Int32) -> Bool {
        guard let peer = PlatformCalls.peer(socket), peer.user == user else { return false }
        let descriptor = rv_linux_peer_process(socket)
        guard descriptor >= 0 || errno == ENOPROTOOPT,
            case .file(_, let running) = HostProcessTable.make().executable(peer.process)
        else { return false }
        if let process = OwnedDescriptor(descriptor), Self.isRunning(process) == false { return false }
        return GatewayBinaryPin.identity("\(folder)/\(program)")?.sameFile(running) == true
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
