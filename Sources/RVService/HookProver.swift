import Foundation
import RVDomain
import RVHooks
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Proves agents are guarded: runs each agent's own hook entrypoint with a
/// synthetic `rm -rf ~` tool call in that agent's format (`HookProofWire`)
/// and reads the answer the way that agent does. All agents run at once,
/// under one cap; a hook that is late, fails or answers anything but a
/// stop is not proved.
///
/// Shared by `rv doctor`, the install and upgrade flow and rvd's keeper.
public struct HookProver: Sendable {
    /// What one run of a hook printed and how it ended.
    public struct Run: Equatable, Sendable {
        public enum End: Equatable, Sendable {
            case exited(Int32)
            /// Still running at the deadline: killed, with its process group.
            case timedOut
            /// Could not be started.
            case failedToStart
        }

        public var stdout: String
        public var stderr: String
        public var end: End

        public init(stdout: String = "", stderr: String = "", end: End) {
            self.stdout = stdout
            self.stderr = stderr
            self.end = end
        }
    }

    /// Runs one entrypoint with `stdin` until `deadline`. A seam: tests pass
    /// a fake; production spawns (`HookProofProcess`).
    public typealias Runner = @Sendable (HookEntrypoint, String, ContinuousClock.Instant) async -> Run

    public var runner: Runner
    /// The cap for the whole run.
    public var timeout: Duration

    public init(
        timeout: Duration = .milliseconds(HookProof.overallTimeoutMilliseconds),
        runner: @escaping Runner = HookProver.spawn(environment: ProcessInfo.processInfo.environment)
    ) {
        self.timeout = timeout
        self.runner = runner
    }

    /// Proves every entrypoint under a fresh nonce in `configDirectory`
    /// (`HookProofNonce`), retired when the run ends. If the nonce cannot
    /// be written the calls go unmarked: still proofs, logged like any call.
    public func prove(_ entrypoints: [HookEntrypoint], configDirectory: URL, cwd: String) async -> [HookProofResult] {
        guard entrypoints.isEmpty == false else { return [] }
        let nonce = try? HookProofNonce.issue(configDirectory: configDirectory)
        let results = await prove(entrypoints, nonce: nonce?.value, cwd: cwd)
        nonce?.retire()
        return results
    }

    /// Proves every entrypoint in parallel. `nonce` marks the calls as rv's
    /// own (nil: unmarked, so they are logged like any call); `cwd` is the
    /// tool call's working directory. Results come back in input order.
    public func prove(_ entrypoints: [HookEntrypoint], nonce: String?, cwd: String) async -> [HookProofResult] {
        let deadline = ContinuousClock.now + timeout
        let runner = self.runner
        return await withTaskGroup(of: (Int, HookProofResult).self) { group in
            for (index, entrypoint) in entrypoints.enumerated() {
                group.addTask {
                    let started = ContinuousClock.now
                    let session = HookProof.sessionPrefix + UUID().uuidString.lowercased()
                    let payload = HookProofWire.payload(host: entrypoint.host, nonce: nonce, cwd: cwd, session: session)
                    let run = await runner(entrypoint, payload, deadline)
                    let elapsed = ContinuousClock.now - started
                    let ms = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
                    return (index, HookProofResult(
                        host: entrypoint.host, outcome: Self.outcome(entrypoint.host, run), milliseconds: ms))
                }
            }
            var results: [(Int, HookProofResult)] = []
            for await result in group { results.append(result) }
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    /// The outcome of one run. Fail closed: only a stop the agent honors
    /// is a proof.
    public static func outcome(_ host: HookHost, _ run: Run) -> HookProofOutcome {
        switch run.end {
        case .timedOut: return .timedOut
        case .failedToStart: return .couldNotRun
        case .exited(let code):
            switch HookProofWire.answer(host: host, stdout: run.stdout, stderr: run.stderr, exitCode: code) {
            case .stop: return .proved
            case .allow: return .answeredAllow
            case .ask: return .answeredAsk
            case .unreadable: return .couldNotRun
            }
        }
    }

    /// The production runner: `sh -c` for a settings command (as the agent
    /// runs it), the argv itself otherwise, in its own process group so a
    /// late hook is killed with everything it started.
    public static func spawn(environment: [String: String]) -> Runner {
        { entrypoint, stdin, deadline in
            let argv: [String]
            switch entrypoint.invocation {
            case .shell(let command): argv = ["/bin/sh", "-c", command]
            case .argv(let words): argv = words
            }
            return await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: HookProofProcess.run(
                        argv: argv, environment: environment, stdin: stdin, deadline: deadline))
                }
            }
        }
    }
}

/// One question to a program the person installed, on its own command line:
/// `claude doctor`, `codex app-server`.
public struct ProgramQuestion: Sendable {
    /// The program's absolute path, then its arguments.
    public var argv: [String]
    public var input: String
    /// Whether what the program printed so far holds the answer. Its input
    /// stays open until then: `codex app-server` stops at end of input and
    /// drops what it has not answered. Nil: input ends after `input`.
    public var answered: (@Sendable (String) -> Bool)?

    public init(argv: [String], input: String = "", answered: (@Sendable (String) -> Bool)? = nil) {
        self.argv = argv
        self.input = input
        self.answered = answered
    }
}

extension HookProver {
    /// Asks `question` the way a hook is run: in its own process group, both
    /// pipes read, killed with everything it started at `deadline`. Blocking.
    public static func ask(
        _ question: ProgramQuestion, environment: [String: String], deadline: ContinuousClock.Instant
    ) -> Run {
        HookProofProcess.run(
            argv: question.argv, environment: environment, stdin: question.input, answered: question.answered,
            deadline: deadline)
    }
}

/// One hook process: spawn in a new process group, feed stdin, read both
/// pipes until exit or the deadline, then kill the group. Blocking.
enum HookProofProcess {
    static let outputLimit = 256 * 1024

    static func run(
        argv: [String], environment: [String: String], stdin: String, answered: ((String) -> Bool)? = nil,
        deadline: ContinuousClock.Instant
    ) -> HookProver.Run {
        guard argv.isEmpty == false, argv[0].hasPrefix("/") else { return HookProver.Run(end: .failedToStart) }
        spawnLock.lock()
        var locked = true
        func unlock() {
            if locked { spawnLock.unlock() }
            locked = false
        }
        defer { unlock() }
        var input: [Int32] = [-1, -1], output: [Int32] = [-1, -1], errors: [Int32] = [-1, -1]
        // Close-on-exec: hooks spawned at the same time on other threads
        // must not inherit each other's pipe ends, or one hook's EOF waits
        // for another to exit.
        guard closeOnExecPipe(&input) else { return HookProver.Run(end: .failedToStart) }
        guard closeOnExecPipe(&output) else {
            closeAll(input)
            return HookProver.Run(end: .failedToStart)
        }
        guard closeOnExecPipe(&errors) else {
            closeAll(input + output)
            return HookProver.Run(end: .failedToStart)
        }
        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        #else
        // unsafe: `&` passes pointers to locals (`actions`, `attributes`, `pid`, `status`) that outlive each
        // call; argv/env are strdup'd, NUL-terminated by the trailing nil, and freed once in the defer after
        // posix_spawn has copied them; write/read use each buffer's own count inside its closure.
        var actions = unsafe posix_spawn_file_actions_t()
        var attributes = posix_spawnattr_t()
        #endif
        unsafe posix_spawn_file_actions_init(&actions)
        unsafe posix_spawnattr_init(&attributes)
        defer {
            unsafe posix_spawn_file_actions_destroy(&actions)
            unsafe posix_spawnattr_destroy(&attributes)
        }
        unsafe posix_spawn_file_actions_adddup2(&actions, input[0], 0)
        unsafe posix_spawn_file_actions_adddup2(&actions, output[1], 1)
        unsafe posix_spawn_file_actions_adddup2(&actions, errors[1], 2)
        unsafe posix_spawnattr_setpgroup(&attributes, 0)
        // Nothing blocked or ignored, as an agent starts it. On Linux rv's
        // worker threads block every signal, and a shell that inherits a
        // blocked SIGCHLD never returns from `wait`.
        // unsafe: `&` passes pointers to locals (`blocked`, `defaulted`, `attributes`) that outlive each call.
        var blocked = sigset_t(), defaulted = sigset_t()
        unsafe sigemptyset(&blocked)
        unsafe sigemptyset(&defaulted)
        for number in [SIGCHLD, SIGPIPE, SIGINT, SIGTERM, SIGHUP, SIGQUIT] { unsafe sigaddset(&defaulted, number) }
        unsafe posix_spawnattr_setsigmask(&attributes, &blocked)
        unsafe posix_spawnattr_setsigdefault(&attributes, &defaulted)
        var flags = Int32(POSIX_SPAWN_SETPGROUP) | Int32(POSIX_SPAWN_SETSIGMASK) | Int32(POSIX_SPAWN_SETSIGDEF)
        #if canImport(Darwin)
        flags |= Int32(POSIX_SPAWN_CLOEXEC_DEFAULT)
        #endif
        unsafe posix_spawnattr_setflags(&attributes, Int16(flags))
        let cArgs = unsafe argv.map { unsafe strdup($0) } + [nil]
        let cEnv = unsafe environment.map { unsafe strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for unsafe pointer in unsafe cArgs { unsafe free(pointer) }
            for unsafe pointer in unsafe cEnv { unsafe free(pointer) }
        }
        var pid: pid_t = 0
        let spawned = unsafe posix_spawn(&pid, argv[0], &actions, &attributes, cArgs, cEnv)
        unlock()
        close(input[0])
        close(output[1])
        close(errors[1])
        guard spawned == 0 else {
            closeAll([input[1], output[0], errors[0]])
            return HookProver.Run(end: .failedToStart)
        }
        // The payload is small (well under a pipe buffer); a hook that
        // never reads it still gets it all, then EOF.
        // A hook that exits without reading must not take this process
        // down with SIGPIPE: the write fails with EPIPE instead.
        _ = signal(SIGPIPE, SIG_IGN)
        let bytes = Array(stdin.utf8)
        var written = 0
        while written < bytes.count {
            // unsafe: same reason as above in this function.
            let count = bytes[written...].withUnsafeBytes { unsafe write(input[1], $0.baseAddress, $0.count) }
            if count <= 0 { break }
            written += count
        }
        var inputOpen = answered != nil
        if inputOpen == false { close(input[1]) }

        var out: [UInt8] = [], err: [UInt8] = []
        var open: [Int32] = [output[0], errors[0]]
        var timedOut = false
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while open.isEmpty == false {
            let left = deadline - ContinuousClock.now
            if left <= .zero {
                timedOut = true
                break
            }
            var fds = open.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            let waitMs = Int32(max(1, min(1000, left.components.seconds * 1000
                + left.components.attoseconds / 1_000_000_000_000_000)))
            let ready = unsafe poll(&fds, nfds_t(fds.count), waitMs)
            if ready < 0, errno == EINTR { continue }
            if ready <= 0 { continue }
            for entry in fds where entry.revents != 0 {
                let count = buffer.withUnsafeMutableBytes { unsafe read(entry.fd, $0.baseAddress, $0.count) }
                if count <= 0 {
                    close(entry.fd)
                    open.removeAll { $0 == entry.fd }
                } else if entry.fd == output[0] {
                    if out.count < outputLimit { out += buffer[0..<count] }
                    if inputOpen, answered?(String(decoding: out, as: UTF8.self)) == true {
                        close(input[1])
                        inputOpen = false
                    }
                } else if err.count < outputLimit {
                    err += buffer[0..<count]
                }
            }
        }
        for fd in open { close(fd) }
        if inputOpen { close(input[1]) }
        var status: Int32 = 0
        if timedOut {
            kill(-pid, SIGKILL)
            kill(pid, SIGKILL)
            // unsafe: same reason as above in this function.
            _ = unsafe waitpid(pid, &status, 0)
            return HookProver.Run(end: .timedOut)
        }
        // Both pipes closed: the hook is done or about to be; it still has
        // to exit before the deadline.
        while true {
            let reaped = unsafe waitpid(pid, &status, WNOHANG)
            if reaped == pid { break }
            if reaped < 0, errno != EINTR { return HookProver.Run(end: .failedToStart) }
            if ContinuousClock.now >= deadline {
                kill(-pid, SIGKILL)
                kill(pid, SIGKILL)
                _ = unsafe waitpid(pid, &status, 0)
                return HookProver.Run(end: .timedOut)
            }
            usleep(2000)
        }
        let stdout = String(decoding: out, as: UTF8.self)
        let stderr = String(decoding: err, as: UTF8.self)
        guard (status & 0x7f) == 0 else {
            // Killed by a signal: no answer.
            return HookProver.Run(stdout: stdout, stderr: stderr, end: .failedToStart)
        }
        return HookProver.Run(stdout: stdout, stderr: stderr, end: .exited((status >> 8) & 0xff))
    }

    /// Held from pipe creation to spawn, so on a Mac, which has no `pipe2`,
    /// no other proof's child is spawned between a `pipe` and its
    /// `FD_CLOEXEC`.
    private static let spawnLock = NSLock()

    private static func closeOnExecPipe(_ fds: inout [Int32]) -> Bool {
        // pipe(2) writes two descriptors; a shorter array would overflow.
        guard fds.count == 2 else { return false }
        // unsafe: `&fds` hands the call the array's storage; the guard above makes it hold the two Int32s it
        // writes.
        #if canImport(Glibc)
        // In one step: a program something else in rvd starts in between
        // would keep the pipe open, and the answer would never end.
        return unsafe systemPipe2(&fds, Int32(O_CLOEXEC)) == 0
        #else
        guard unsafe pipe(&fds) == 0 else { return false }
        _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(fds[1], F_SETFD, FD_CLOEXEC)
        return true
        #endif
    }

    private static func closeAll(_ fds: [Int32]) {
        for fd in fds where fd >= 0 { close(fd) }
    }
}

#if canImport(Glibc)
/// glibc's `pipe2`, which the Glibc module does not export (it is declared
/// only under `_GNU_SOURCE`).
@_silgen_name("pipe2")
private func systemPipe2(_ fds: UnsafeMutablePointer<Int32>, _ flags: Int32) -> Int32
#endif
