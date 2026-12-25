#if os(macOS) || os(Linux)
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Who is at the other end of a workspace host's control socket: the check
/// the host makes of a client, and a client of the host.
enum WorkspaceHostPeer {
    /// Nil refuses the connection: the peer could not be read, or runs as
    /// another user. Which role is enough is the caller's to say.
    static func evidence(_ socket: Int32) -> PlatformPeerEvidence? {
        #if os(macOS)
        let trust = (try? ProtectedPeerTrustConfiguration.installed()) ?? .denyAll
        guard let peer = try? WorkspacePeerAuthenticator.capture(fd: socket, trust: trust),
            peer.effectiveUserID == getuid()
        else { return nil }
        return peer
        #else
        return LinuxPeerIdentity.installed()?.evidence(socket)
        #endif
    }
}
#endif
