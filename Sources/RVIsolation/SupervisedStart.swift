#if os(macOS) || os(Linux)
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import RVIsolationCore

/// One runtime's process, about to be started: stopped before its image
/// runs, the leader of its own group, in the workspace, and holding stdio,
/// the handshake's write end on fd 3, the admission pipes' child ends on
/// fds 4 and 5, and nothing else of rv's.
///
/// With a terminal it leads a session of its own as well, with the
/// terminal's other end as its stdio. On the Mac the command it starts
/// (`rv-pty-claim`) makes that its controlling terminal once it is resumed;
/// on Linux `rv-isolation-exec --stopped` has done so before it stops.
struct SupervisedStart {
    let path: String
    let arguments: [String]
    let environment: [String]
    /// Where it starts.
    let directory: String
    let io: IsolatedIO
    let terminalPath: String?
    let handshake: (read: Int32, write: Int32)
    let admission: RuntimeAdmissionPipes

    /// `/dev/null`, moved above every number the child is given.
    private static func nullDevice() -> OwnedDescriptor? {
        guard var null = OwnedDescriptor(open("/dev/null", O_RDWR | O_CLOEXEC)), null.relocate(above: 16) else {
            return nil
        }
        return null
    }
}

#if os(macOS)
extension SupervisedStart {
    /// Starts it, stopped, unless `ifStill` says no: that is asked last,
    /// with nothing between it and the spawn. Every parent descriptor stays
    /// the caller's to close.
    func run(ifStill: () -> Bool) -> Result<pid_t, IsolationApplyError> {
        var null: OwnedDescriptor?
        if case .discard = io {
            null = Self.nullDevice()
            guard null != nil else { return .failure(.processSpawnFailed) }
        }
        // SETSID is not combined with SETPGROUP. The recorded process group
        // is the session leader's pid. START_SUSPENDED holds the image until
        // that group is durable.
        let group = terminalPath == nil ? POSIX_SPAWN_SETPGROUP : POSIX_SPAWN_SETSID
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else {
            return .failure(.lifetimeBoundaryFailed)
        }
        defer { posix_spawnattr_destroy(&attributes) }
        // Every parent descriptor is close-on-exec unless a file action grants it.
        let flags = Int16(group | POSIX_SPAWN_CLOEXEC_DEFAULT) | Int16(POSIX_SPAWN_START_SUSPENDED)
            | Int16(POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)
        guard posix_spawnattr_setflags(&attributes, flags) == 0 else {
            return .failure(.lifetimeBoundaryFailed)
        }
        // The host thread often has SIGINT blocked or ignored. A terminal child
        // must receive VINTR with the default action, or Ctrl-C never lands.
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        var defaulted = sigset_t()
        sigemptyset(&defaulted)
        for number in [SIGINT, SIGQUIT, SIGHUP, SIGTERM, SIGTSTP, SIGTTIN, SIGTTOU, SIGWINCH, SIGINFO] {
            sigaddset(&defaulted, number)
        }
        guard posix_spawnattr_setsigmask(&attributes, &emptyMask) == 0,
            posix_spawnattr_setsigdefault(&attributes, &defaulted) == 0
        else {
            return .failure(.lifetimeBoundaryFailed)
        }
        if terminalPath == nil {
            guard posix_spawnattr_setpgroup(&attributes, 0) == 0 else {
                return .failure(.lifetimeBoundaryFailed)
            }
        }
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            return .failure(.processSpawnFailed)
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        let chdirResult = directory.withCString { path in
            if #available(macOS 26, *) {
                posix_spawn_file_actions_addchdir(&actions, path)
            } else {
                posix_spawn_file_actions_addchdir_np(&actions, path)
            }
        }
        guard chdirResult == 0,
            installGrantedDescriptorActions(
                &actions, io: io, readEnd: handshake.read, writeEnd: handshake.write, null: null?.raw,
                slavePath: terminalPath),
            installAdmissionDescriptors(&actions, pipes: admission)
        else {
            return .failure(.processSpawnFailed)
        }
        let argv = SpawnPointers(arguments)
        let envp = SpawnPointers(environment)
        defer {
            argv.release()
            envp.release()
        }
        guard ifStill() else { return .failure(.workspaceInodeBoundaryFailed) }
        var pid: pid_t = 0
        let spawned = argv.withPointers { argvPointer in
            envp.withPointers { envPointer in
                posix_spawn(&pid, path, &actions, &attributes, argvPointer, envPointer)
            }
        }
        // Doubly nested withPointers yields Int??; unwrap both levels
        // explicitly so inner nil fails closed without relying on
        // Optional-promoted ==.
        guard let spawned, let status = spawned, status == 0, pid > 1 else {
            return .failure(.processSpawnFailed)
        }
        return .success(pid)
    }
}

/// Grants stdio and the handshake write end. Admission fds are added by the
/// caller after this returns, so a `/dev/null` close cannot drop them.
/// The handshake is installed first so a later `/dev/null` dup cannot overwrite
/// a pipe end on 0, 1, or 2 before it is copied to fd 3.
/// `null` is `/dev/null`, at fd 16 or above. Were it fd 3, the close of the
/// extra descriptor would drop the handshake write end just installed there.
/// `POSIX_SPAWN_CLOEXEC_DEFAULT` closes every descriptor these file actions
/// do not grant, including the log and any socket the parent still holds.
private func installGrantedDescriptorActions(
    _ actions: inout posix_spawn_file_actions_t?,
    io: IsolatedIO,
    readEnd: Int32,
    writeEnd: Int32,
    null: Int32?,
    slavePath: String?
) -> Bool {
    if writeEnd == 3 {
        guard posix_spawn_file_actions_addinherit_np(&actions, writeEnd) == 0 else {
            return false
        }
    } else {
        guard posix_spawn_file_actions_adddup2(&actions, writeEnd, 3) == 0 else {
            return false
        }
    }
    if readEnd != 3 {
        guard posix_spawn_file_actions_addclose(&actions, readEnd) == 0 else {
            return false
        }
    }
    if writeEnd != 3 {
        guard posix_spawn_file_actions_addclose(&actions, writeEnd) == 0 else {
            return false
        }
    }
    switch io {
    case .inherit:
        return posix_spawn_file_actions_addinherit_np(&actions, STDIN_FILENO) == 0
            && posix_spawn_file_actions_addinherit_np(&actions, STDOUT_FILENO) == 0
            && posix_spawn_file_actions_addinherit_np(&actions, STDERR_FILENO) == 0
    case .discard:
        guard let null,
            posix_spawn_file_actions_adddup2(&actions, null, STDIN_FILENO) == 0,
            posix_spawn_file_actions_adddup2(&actions, null, STDOUT_FILENO) == 0,
            posix_spawn_file_actions_adddup2(&actions, null, STDERR_FILENO) == 0,
            posix_spawn_file_actions_addclose(&actions, null) == 0
        else {
            return false
        }
        return true
    case .pseudoTerminal:
        guard let slavePath else { return false }
        let opened = slavePath.withCString { path in
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, path, O_RDWR, 0)
        }
        guard opened == 0,
            posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDOUT_FILENO) == 0,
            posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDERR_FILENO) == 0
        else {
            return false
        }
        return true
    }
}

private func installAdmissionDescriptors(
    _ actions: inout posix_spawn_file_actions_t?,
    pipes: RuntimeAdmissionPipes
) -> Bool {
    guard posix_spawn_file_actions_adddup2(
        &actions,
        pipes.requestWrite,
        RuntimeAdmissionDescriptors.request
    ) == 0
    else {
        return false
    }
    guard posix_spawn_file_actions_adddup2(
        &actions,
        pipes.responseRead,
        RuntimeAdmissionDescriptors.response
    ) == 0
    else {
        return false
    }
    let sources = [
        pipes.requestRead, pipes.requestWrite, pipes.responseRead, pipes.responseWrite,
    ]
    for fd in sources {
        guard posix_spawn_file_actions_addclose(&actions, fd) == 0 else { return false }
    }
    return true
}
#else
extension SupervisedStart {
    /// Starts it, stopped, unless `ifStill` says no, which is asked last.
    /// Every parent descriptor stays the caller's to close.
    func run(ifStill: () -> Bool) -> Result<pid_t, IsolationApplyError> {
        var descriptors: [Int32: Int32] = [
            3: handshake.write,
            RuntimeAdmissionDescriptors.request: admission.requestWrite,
            RuntimeAdmissionDescriptors.response: admission.responseRead,
        ]
        var null: OwnedDescriptor?
        switch io {
        case .inherit:
            for number in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] { descriptors[number] = number }
        case .discard:
            null = Self.nullDevice()
            guard let device = null?.raw else { return .failure(.processSpawnFailed) }
            for number in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] { descriptors[number] = device }
        case .pseudoTerminal:
            // The launcher opens it, as fds 0 to 2.
            guard terminalPath != nil else { return .failure(.processSpawnFailed) }
        }
        guard ifStill() else { return .failure(.workspaceInodeBoundaryFailed) }
        return SecretRunProcess.spawnSuspended(
            executable: path, arguments: arguments, environment: environment, descriptors: descriptors,
            terminal: terminalPath, workingDirectory: directory
        ).mapError { refusal in
            StderrWriter.write(Data("rv could not start the agent: \(refusal.message)\n".utf8))
            return .processSpawnFailed
        }
    }
}
#endif
#endif
