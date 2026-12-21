#if os(macOS) && !arch(arm64)
#error("rv v1 is Apple Silicon only")
#endif

import Foundation
import RVMCP
import RVService

@main
enum RVD {
    static let homeRequired =
        "rvd: HOME is required, as an absolute path (rvd keeps its policy and audit log in ~/.config/rv)\n"

    static func main() {
        // A write to a closed stdout or stderr pipe fails with EPIPE instead
        // of killing rvd. On Darwin this is per open file, so the children
        // rvd spawns keep SIGPIPE at its default; a closed descriptor
        // (EBADF) cannot raise SIGPIPE, so the result is ignored. Linux has
        // no per-file flag: ignore SIGPIPE process-wide. systemd already did
        // for its unit; a direct start (DirectRvd) gives rvd the default.
        // Sockets and helper pipes already expect EPIPE.
        #if canImport(Darwin)
        _ = fcntl(STDOUT_FILENO, F_SETNOSIGPIPE, 1)
        _ = fcntl(STDERR_FILENO, F_SETNOSIGPIPE, 1)
        #else
        signal(SIGPIPE, SIG_IGN)
        #endif
        // launchd hands rvd /dev/null; keep failures visible in the log
        // (a regular file, which cannot raise SIGPIPE).
        RVDLogFile.captureDiscardedStderr()
        do {
            let configuration = try RVDLaunch.parse(arguments: ProcessInfo.processInfo.arguments)
            if configuration.printHelp {
                try? FileHandle.standardOutput.write(contentsOf: Data(RVDLaunch.usage.utf8))
                return
            }
            if configuration.printVersion {
                do {
                    try FileHandle.standardOutput.write(contentsOf: Data((RVDLaunch.versionLine + "\n").utf8))
                } catch {
                    Foundation.exit(1)
                }
                return
            }
            watchMCPSetups()
            try RVDProcess.run(configuration: configuration)
        } catch RVDLaunchError.socketUnsupported {
            try? FileHandle.standardError.write(contentsOf:
                Data("rvd: production transport is XPC; --socket is not supported\n".utf8)
            )
            Foundation.exit(2)
        } catch RVDLaunchError.unknownArgument(let argument) {
            // Usage error: exit at once (no supervisor backoff; launchd
            // and systemd never pass an argument rvd does not take).
            try? FileHandle.standardError.write(contentsOf: Data(
                RVDLaunch.unknownArgumentMessage(argument).utf8))
            Foundation.exit(64)
        } catch RVDLaunchError.homeRequired {
            try? FileHandle.standardError.write(contentsOf: Data(homeRequired.utf8))
            exitOnConfigurationError()
        } catch UnixSocketPathError.runtimeDirectoryMissing {
            #if os(Linux)
            let message = "rvd: XDG_RUNTIME_DIR is set but empty; unset it (rvd then uses /run/user/\(getuid())) "
                + "or set it to a directory only you can access\n"
            #else
            // macOS: the socket path is under HOME, so this is the same refusal.
            let message = homeRequired
            #endif
            try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
            exitOnConfigurationError()
        } catch UnixSocketPathError.userRuntimeDirectoryUnavailable(let directory) {
            // No login manager made the runtime directory (containers, WSL,
            // logins without logind) and rvd could not make it either, or
            // it is not one only this account can write. Say which.
            let problem = UnixSocketPath.userRuntimeDirectoryProblem(directory)
            let message = "rvd: XDG_RUNTIME_DIR is unset, so rvd listens in \(directory) "
                + "(yours, mode 0700), and cannot: \(problem.reason)\n"
                + "rvd: fix: \(problem.fix); "
                + "or set XDG_RUNTIME_DIR to a directory only you can access, for rvd and for your agents\n"
            try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
            exitOnConfigurationError()
        } catch UnixSocketPathError.permission {
            let socket = (try? UnixSocketPath.production())?.path ?? "the socket path"
            let message = "rvd: refusing to listen at \(socket): the directories above it must be yours "
                + "and not writable by group or others, and only a socket may sit at that path\n"
            try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
            exitOnConfigurationError()
        } catch {
            try? FileHandle.standardError.write(contentsOf:
                Data(RVDLogFile.line("rvd: launch failed: \(RVDLogFile.describe(error))").utf8)
            )
            Foundation.exit(1)
        }
    }

    /// Says once when an app asks rv for an MCP server rv no longer has.
    /// Only for the owner's own rvd, as `RVDWorkspaceSweep` is: a test HOME
    /// posts no notification.
    private static func watchMCPSetups() {
        let environment = ProcessInfo.processInfo.environment
        guard let home = RVDLaunch.validatedHome(environment: environment),
            RVDStateMarker.passwdPath(ifHomeIs: home) != nil
        else { return }
        let folder = URL(fileURLWithPath: home, isDirectory: true)
        let rv = URL(fileURLWithPath: MCPExecutable.currentPath()).deletingLastPathComponent().appendingPathComponent("rv")
        look(MCPSetupWatch(
            home: folder, configDirectory: folder.appendingPathComponent(".config/rv", isDirectory: true),
            environment: environment, rvExecutable: rv.path))
    }

    private static func look(_ watch: MCPSetupWatch) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(MCPSetupWatch.interval)) {
            var watch = watch
            if let news = watch.look() {
                try? FileHandle.standardError.write(contentsOf: Data(RVDLogFile.line("rvd: \(news)").utf8))
                FirstSaveNotice.postSystemNotification(news)
            }
            look(watch)
        }
    }

    /// These errors fail the same way on every start until the owner fixes
    /// the configuration. Under launchd or systemd, which relaunch rvd at
    /// once, wait first so the loop runs once a minute, not every few
    /// seconds. Run by hand, exit at once.
    static func exitOnConfigurationError() -> Never {
        if StartupBackoff.isSupervised(environment: ProcessInfo.processInfo.environment) {
            Thread.sleep(forTimeInterval: Double(StartupBackoff.configErrorPause.components.seconds))
        }
        Foundation.exit(1)
    }
}
