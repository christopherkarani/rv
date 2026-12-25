#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Runs an agent's own sign-in (`codex login`), or a command of rv's that
/// `rv term` hands the screen to, in this terminal and in rv's own process
/// group. Foundation's `Process` puts the child in a new group: the terminal
/// then treats it as a background job, and the first read or raw-mode switch
/// stops it with SIGTTIN/SIGTTOU, so it hangs with nothing on screen.
enum LoginForegroundSpawn {
    /// The exit status, or nil when the command could not be started.
    /// rv ignores Ctrl-C and Ctrl-\ while the child runs, so they reach the
    /// child alone; rv then reports its exit. It starts in `folder`, or
    /// where rv is.
    static func run(path: String, arguments: [String], environment: [String: String], folder: String? = nil) -> Int32? {
        run(path: path, arguments: arguments, environment: environment, folder: folder, output: nil) { pid in
            switch reap(pid, block: true) {
            case .exited(let status): status
            case .running, .lost: nil
            }
        }
    }

    /// `run` with the child's stdout and stderr on `output` (a pipe's write
    /// end; stdin stays this terminal), and `wait` deciding how to wait for
    /// `pid`: it returns the exit status, or nil when it could not tell.
    static func run(
        path: String, arguments: [String], environment: [String: String], folder: String? = nil, output: Int32?,
        wait: (pid_t) -> Int32?
    ) -> Int32? {
        let argv = ([path] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        let oldInterrupt = signal(SIGINT, SIG_IGN)
        let oldQuit = signal(SIGQUIT, SIG_IGN)
        defer {
            _ = signal(SIGINT, oldInterrupt)
            _ = signal(SIGQUIT, oldQuit)
        }
        #if canImport(Darwin)
        var attributes: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        #else
        var attributes = posix_spawnattr_t()
        var actions = posix_spawn_file_actions_t()
        #endif
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { _ = posix_spawnattr_destroy(&attributes) }
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { _ = posix_spawn_file_actions_destroy(&actions) }
        if let output {
            guard posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO) == 0,
                posix_spawn_file_actions_adddup2(&actions, output, STDERR_FILENO) == 0
            else { return nil }
        }
        if let folder {
            #if canImport(Darwin)
            let entered = if #available(macOS 26, *) {
                posix_spawn_file_actions_addchdir(&actions, folder)
            } else {
                posix_spawn_file_actions_addchdir_np(&actions, folder)
            }
            #else
            let entered = posix_spawn_file_actions_addchdir_np(&actions, folder)
            #endif
            guard entered == 0 else { return nil }
        }
        // No POSIX_SPAWN_SETPGROUP: the child stays in the terminal's
        // foreground group. It gets an empty mask and default dispositions
        // for the two signals rv ignores meanwhile.
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        var defaults = sigset_t()
        sigemptyset(&defaults)
        sigaddset(&defaults, SIGINT)
        sigaddset(&defaults, SIGQUIT)
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)) == 0,
            posix_spawnattr_setsigmask(&attributes, &emptyMask) == 0,
            posix_spawnattr_setsigdefault(&attributes, &defaults) == 0
        else { return nil }
        var pid: pid_t = 0
        guard posix_spawn(&pid, path, &actions, &attributes, argv, envp) == 0 else { return nil }
        return wait(pid)
    }

    enum Reaped: Equatable {
        case running
        case exited(Int32)
        /// `waitpid` failed: the child's end is unknown.
        case lost
    }

    /// The child's exit status (128 + signal when a signal ended it); with
    /// `block` false, `.running` while it still runs.
    static func reap(_ pid: pid_t, block: Bool) -> Reaped {
        var status: Int32 = 0
        while true {
            let reaped = waitpid(pid, &status, block ? 0 : WNOHANG)
            if reaped == pid { break }
            if reaped == 0 { return .running }
            guard errno == EINTR else { return .lost }
        }
        if status & 0o177 == 0 { return .exited((status >> 8) & 0xff) }
        return .exited(128 + (status & 0o177))
    }
}
