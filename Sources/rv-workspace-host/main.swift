#if os(macOS) && !arch(arm64)
#error("rv v1 is Apple Silicon only")
#endif

import Foundation
import RVDomain

#if canImport(Darwin)
import Darwin
import RVIsolation
import RVService
#elseif os(Linux)
import Glibc
import RVIsolation
import RVService
#endif

@main
enum WorkspaceHostMain {
    static func main() {
        #if os(macOS)
        run { workspace in
            let bridge = WorkspaceHostBridgeClient()
            return WorkspaceHostProcess.run(
                workspace: workspace,
                admission: HostRuntimeAdmission.configuration(bridge: bridge),
                principalBridge: { authority in
                    Task {
                        do { try await bridge.connect(authority) }
                        catch { complain("principal bridge unavailable") }
                    }
                },
                prepareBridge: { handler in bridge.setPrepareHandler(handler) },
                redeemBridge: { handler in bridge.setRedeemHandler(handler) }
            )
        }
        #elseif os(Linux)
        guard LinuxBoxSupport.isOpen(.workspaceRun) else { refuse() }
        run { workspace in
            // What a program in the box asks rv to run is refused. What rv
            // holds on its way out (a key, a push, an upload) waits for the
            // owner at rvd.
            let line = HostLineClient()
            var admission = RuntimeAdmissionConfiguration.failClosed
            admission.askBackend = line
            return WorkspaceHostProcess.run(
                workspace: workspace, admission: admission, principalBridge: { line.serve($0) })
        }
        #else
        refuse()
        #endif
    }

    private static func complain(_ text: String) {
        FileHandle.standardError.write(Data("rv-workspace-host: \(text)\n".utf8))
    }

    private static func refuse() -> Never {
        complain(ContainedRuntimeRefusal.message)
        exit(2)
    }

    #if os(macOS) || os(Linux)
    /// Hosts the workspace the command line names, until it closes.
    private static func run(_ host: (String) -> Int32) -> Never {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard arguments.count == 2,
            arguments[0] == "--workspace",
            arguments[1].isEmpty == false,
            arguments[1].contains("\0") == false
        else {
            complain("usage: rv-workspace-host --workspace <path>")
            exit(WorkspaceHostExit.unsupported)
        }
        _ = setsid()
        // The creating terminal may close. A client disconnect must not kill the host.
        // SIGTERM and SIGINT keep the default terminate action so the lock drops
        // and the next start recovers.
        resetSignalMask()
        signal(SIGHUP, SIG_IGN)
        signal(SIGPIPE, SIG_IGN)
        // Ignored child-exit signals are inherited (`trap '' CHLD`) and make
        // the kernel drop exit statuses, so an ended box would look alive.
        signal(SIGCHLD, SIG_DFL)
        exit(host(arguments[1]))
    }

    /// The daemon owns its signal mask. `rv` spawns the host from a Swift
    /// cooperative thread, where SIGTERM/SIGINT arrive blocked, and
    /// `posix_spawn` inherits the spawner's mask. Without this reset the
    /// host ignores SIGTERM despite the default disposition, so kill-based
    /// supervision and crash recovery never trigger.
    private static func resetSignalMask() {
        var empty = sigset_t()
        sigemptyset(&empty)
        _ = pthread_sigmask(SIG_SETMASK, &empty, nil)
    }
    #endif
}
