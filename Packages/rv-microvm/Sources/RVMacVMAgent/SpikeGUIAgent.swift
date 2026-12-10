// SPIKE ONLY (Mac box spike S4, Scripts/spikes/macbox). Never merge.
import Darwin
import Foundation
import RVMicroVMCore

/// `rv-macvm-agent gui-agent`: the same exec sessions as the root daemon,
/// served from a LaunchAgent in the logged-in user's session. Commands run
/// as that user, straight from this process (no `sshd` hop, no user
/// switch), so they belong to the session that owns the screen, the
/// keychain and LaunchServices. Host connections only, as for the daemon.
public enum SpikeGUIAgent {
    public static func run(trampoline: String) -> Never {
        signal(SIGPIPE, SIG_IGN)
        let configuration = AgentConfiguration(
            trampoline: trampoline,
            user: nil,
            // A user process cannot mount a share: the working directory is
            // a plain guest directory, created on first use.
            mountWorkspace: { path in
                do {
                    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
                    return nil
                } catch {
                    return "cannot create \(path): \(error.localizedDescription)"
                }
            },
            connectRelay: { port in Vsock.connectHost(port: UInt32(port)) }
        )
        let listener: Int32
        switch Vsock.listen(port: MacVMSpike.guiAgentPort) {
        case .failure(let message):
            FileHandle.standardError.write(Data("rv-macvm-agent gui-agent: \(message)\n".utf8))
            exit(1)
        case .success(let descriptor):
            listener = descriptor
        }
        while true {
            guard let client = Vsock.acceptHost(listener) else {
                FileHandle.standardError.write(Data("rv-macvm-agent gui-agent: accept failed\n".utf8))
                exit(1)
            }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            Thread.detachNewThread {
                AgentSession.serve(MacVMChannel(descriptor: client), configuration: configuration)
                close(client)
            }
        }
    }
}
