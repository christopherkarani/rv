#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Runs an agent's own sign-in (`claude setup-token`, `codex login`) in
/// this terminal, in rv's own process group. Foundation's `Process` puts the
/// child in a new group on macOS: the terminal then treats it as a
/// background job, and the first read or raw-mode switch stops it with
/// SIGTTIN/SIGTTOU, so the sign-in hangs with nothing on screen.
enum LoginForegroundSpawn {
    /// The exit status, or nil when the command could not be started.
    /// rv ignores Ctrl-C and Ctrl-\ while the child runs, so they reach the
    /// sign-in alone; rv then reports the child's exit.
    static func run(path: String, arguments: [String], environment: [String: String]) -> Int32? {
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
        #else
        var attributes = posix_spawnattr_t()
        #endif
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { _ = posix_spawnattr_destroy(&attributes) }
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
        guard posix_spawn(&pid, path, nil, &attributes, argv, envp) == 0 else { return nil }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            guard errno == EINTR else { return nil }
        }
        if status & 0o177 == 0 { return (status >> 8) & 0xff }
        return 128 + (status & 0o177)
    }
}
