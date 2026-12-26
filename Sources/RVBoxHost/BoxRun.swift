#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import CRVLinux
import Glibc
#endif
import Foundation
import RVMicroVMCore
import Synchronization

/// `rv-microvm run --box-id <id> --box-agent <name>`: one agent session in
/// the project's warm VM (plan pieces 1.5, 1.6).
///
/// Finds the project's holder (``BoxHolder``), starting it when none runs,
/// and relays this process's terminal to the guest command: raw mode,
/// window size, input (with the detach keys, Ctrl-] d), output, and
/// SIGINT/SIGTERM/SIGHUP/SIGQUIT. Ctrl-C itself travels as a byte to the
/// guest pty, which signals the guest's foreground process group; without
/// a terminal the guest command runs under `rv-guest-relay --exec-group`,
/// which forwards signals to its whole group.
///
/// Exit status is the guest's; 125 when nothing ran; 0 after a detach.
package struct BoxRunClient {
    let options: RunOptions
    let box: BoxRunRequest
    let hostEnvironment: [String: String]

    package init(options: RunOptions, box: BoxRunRequest, hostEnvironment: [String: String]) {
        self.options = options
        self.box = box
        self.hostEnvironment = hostEnvironment
    }

    /// How long a start keeps trying to reach its project's holder. The
    /// host waits 45 s for the handshake; a Mac busy with a build can take
    /// many seconds to boot a holder or finish stopping the last one.
    private static let connectSeconds: Double = 30
    /// While connects fail, the holder is started again this often: a
    /// holder that answered `busy` may be one that is stopping, and only a
    /// new one will listen once it is gone.
    private static let restartSeconds: Double = 2

    package func run() async -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        // The holder copies the staged home before the guest command
        // starts; after the run it is only a leftover.
        defer { removeHomeStage() }
        let terminal = isatty(STDIN_FILENO) == 1
        let request = makeRequest(terminal: terminal)
        if let line = BoxEgressCheck.refusal(environment: request.environment, relayPorts: options.relayPorts) {
            report(line)
            return MicroVMExit.couldNotEstablish
        }
        // This start's own reason, if it fails before the agent runs, is
        // the only one rv shows (``BoxStartFailureNote``).
        let noteDirectory = BoxProjectVMLayout(stateRoot: options.layout.root.path, project: box.id).directory
        BoxStartFailureNote.remove(directory: noteDirectory)
        let fd: Int32
        switch connectOrStartHolder() {
        case .failure(let error):
            report(error.description)
            BoxStartFailureNote.write([error.description], directory: noteDirectory)
            return MicroVMExit.couldNotEstablish
        case .success(let value):
            fd = value
        }
        SocketBridge.suppressSigpipe(fd)
        guard let body = try? JSONEncoder().encode(request) else {
            close(fd)
            return MicroVMExit.couldNotEstablish
        }
        let session = BoxClientSession(fd: fd, terminal: terminal, handshake: options.handshake)
        guard session.send(.request(Array(body))) else {
            report("the box holder closed the connection")
            BoxStartFailureNote.write(["the box holder closed the connection"], directory: noteDirectory)
            close(fd)
            return MicroVMExit.couldNotEstablish
        }
        if terminal { session.sendSize() }

        guard let stream = HostSignals.stream([SIGTERM, SIGHUP, SIGINT, SIGQUIT, SIGWINCH]) else {
            report("cannot listen for signals: \(String(cString: strerror(errno)))")
            close(fd)
            return MicroVMExit.couldNotEstablish
        }
        let forwarder = Task {
            for await number in stream { session.handle(signal: number) }
        }
        defer { forwarder.cancel() }
        let status = await session.run()
        session.restoreTerminal()
        session.lateNotes.forEach(report)
        if let words = session.failureWords() {
            BoxStartFailureNote.write(words, directory: noteDirectory)
        }
        return status
    }

    private func makeRequest(terminal: Bool) -> BoxAttachRequest {
        var environment: [String] = []
        for name in options.forwardedEnvironment {
            guard let value = hostEnvironment[GuestEnvironment.forwardedPrefix + name], !value.contains("\0") else {
                continue
            }
            environment.append("\(name)=\(value)")
        }
        let terminalEnvironment = terminal
            ? BoxTerminalEnvironment.entries(term: hostEnvironment["TERM"], colorTerm: hostEnvironment["COLORTERM"])
                .map { "\($0.name)=\($0.value)" }
            : []
        return BoxAttachRequest(
            project: box.project, image: options.image, agent: box.agent, command: options.command,
            environment: environment,
            terminal: terminal, terminalEnvironment: terminalEnvironment, relayPorts: options.relayPorts,
            publishPorts: box.publishPorts, homeStage: box.homeStage, gatewayPort: options.gatewayPort,
            source: options.source)
    }

    private func removeHomeStage() {
        guard let token = box.homeStage, BoxHomeStage.isToken(token) else { return }
        let layout = BoxProjectVMLayout(stateRoot: options.layout.root.path, project: box.id)
        try? FileManager.default.removeItem(atPath: "\(layout.homeStage)/\(token)")
    }

    // MARK: Finding the holder

    private func connectOrStartHolder() -> Result<Int32, SetupError> {
        let uid = getuid()
        let socketPath = BoxHolderPaths.socket(uid: uid, project: box.id)
        guard BoxHolderMain.ownPrivateDirectory(BoxHolderPaths.directory(uid: uid)) else {
            return .failure(SetupError("\(BoxHolderPaths.directory(uid: uid)) is not a private directory of this user"))
        }
        if let fd = connectUnix(path: socketPath) { return .success(fd) }
        let deadline = Date().addingTimeInterval(Self.connectSeconds)
        var nextStart = Date.distantPast
        while Date() < deadline {
            if Date() >= nextStart {
                // A real refusal (`error: …`) ends the start at once.
                if case .failure(let error) = startHolder() { return .failure(error) }
                nextStart = Date().addingTimeInterval(Self.restartSeconds)
            }
            if let fd = connectUnix(path: socketPath) { return .success(fd) }
            usleep(100_000)
        }
        return .failure(SetupError("the box holder for \(box.project) did not answer on \(socketPath)"))
    }

    /// Starts `rv-microvm hold` in its own session with a clean signal
    /// state and only the descriptors named here, then waits for its first
    /// line: `ready`, `busy` (another holder won the lock) or `error: ...`.
    private func startHolder() -> Result<Void, SetupError> {
        guard let executable = Bundle.main.executablePath else {
            return .failure(SetupError("cannot find the rv-microvm executable"))
        }
        let boxLayout = BoxProjectVMLayout(stateRoot: options.layout.root.path, project: box.id)
        do {
            try FileManager.default.createDirectory(
                atPath: boxLayout.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return .failure(SetupError("cannot create \(boxLayout.directory): \(error)"))
        }
        var pipeEnds: [Int32] = [-1, -1]
        guard pipe(&pipeEnds) == 0 else {
            return .failure(SetupError("cannot create a pipe: \(String(cString: strerror(errno)))"))
        }
        let (readEnd, writeEnd) = (pipeEnds[0], pipeEnds[1])
        _ = fcntl(readEnd, F_SETFD, FD_CLOEXEC)
        defer { close(readEnd) }

        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        #else
        var actions = posix_spawn_file_actions_t()
        var attributes = posix_spawnattr_t()
        #endif
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "\(boxLayout.directory)/holder.log", O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 3)
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for number in [SIGHUP, SIGINT, SIGTERM, SIGQUIT, SIGPIPE, SIGWINCH, SIGCHLD] { sigaddset(&defaults, number) }
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        posix_spawnattr_setsigmask(&attributes, &mask)
        #if canImport(Darwin)
        posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        #else
        posix_spawnattr_setflags(&attributes, rv_linux_spawn_new_session() | Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        guard rv_linux_spawn_close_from(&actions, 4) == 0 else {
            close(writeEnd)
            return .failure(SetupError("cannot keep this run's descriptors out of the box holder"))
        }
        #endif

        let arguments = [
            executable, "hold",
            "--root", options.layout.root.path,
            "--image", options.image,
            "--workspace", box.project,
            "--box-id", box.id.rawValue,
            "--cpus", String(options.cpus),
            "--memory-mib", String(options.memoryMiB),
            "--ready-fd", "3",
        ] + options.addons.flatMap { ["--addon", $0.argument] }
        var environment = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin"]
        if let home = hostEnvironment["HOME"], home.hasPrefix("/"), !home.contains("\0") {
            environment.append("HOME=\(home)")
        }
        let argv = arguments.map { strdup($0) } + [nil]
        let envp = environment.map { strdup($0) } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        close(writeEnd)
        guard spawned == 0 else {
            return .failure(SetupError("cannot start the box holder: \(String(cString: strerror(spawned)))"))
        }
        let line = Self.readLine(readEnd, timeoutMilliseconds: 30_000)
        switch line {
        case "ready"?, "busy"?:
            return .success(())
        case let line? where line.hasPrefix("error: "):
            return .failure(SetupError(String(line.dropFirst(7))))
        default:
            return .failure(SetupError("the box holder did not start; see \(boxLayout.directory)/holder.log"))
        }
    }

    private static func readLine(_ fd: Int32, timeoutMilliseconds: Int32) -> String? {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while bytes.count < 4096 {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, timeoutMilliseconds)
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else { return nil }
            let count = read(fd, &byte, 1)
            if count < 0, errno == EINTR { continue }
            guard count == 1 else { break }
            if byte == 0x0a { return String(decoding: bytes, as: UTF8.self) }
            bytes.append(byte)
        }
        return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
    }
}

/// The run's side of one attach: frames out, frames in, the terminal.
final class BoxClientSession: Sendable {
    private let fd: Int32
    let terminal: Bool
    private let handshake: RunOptions.Handshake?
    private let writer = Mutex(false)
    private let finished = OneShotStatus()

    private struct State {
        var started = false
        var relaying = false
        var savedTerminal: termios?
        /// The agent's terminal modes, so stepping away turns them off.
        var modes = BoxTerminalModes()
        /// What the holder and this run said before the agent started:
        /// the reason a start that never got going gives rv.
        var said: [String] = []
        var gaveUp = false
        /// What the holder said while the agent ran.
        var late: [String] = []
    }

    private let state = Mutex(State())

    init(fd: Int32, terminal: Bool, handshake: RunOptions.Handshake?) {
        self.fd = fd
        self.terminal = terminal
        self.handshake = handshake
    }

    @discardableResult
    func send(_ frame: BoxAttachFrame) -> Bool {
        writer.withLock { closed in
            guard !closed else { return false }
            return writeAll(fd, frame.encoded)
        }
    }

    func sendSize() {
        var size = winsize()
        guard ioctl(STDIN_FILENO, UInt(TIOCGWINSZ), &size) == 0, size.ws_col > 0, size.ws_row > 0 else { return }
        send(.resize(columns: size.ws_col, rows: size.ws_row))
    }

    func handle(signal number: Int32) {
        if number == SIGWINCH {
            if terminal { sendSize() }
            return
        }
        let started = state.withLock { $0.started }
        guard started else {
            // Before the guest runs, a terminating signal abandons the
            // launch: the holder sees the connection end and starts nothing.
            report("interrupted by signal \(number) before the guest command started")
            finished.signal(MicroVMExit.couldNotEstablish)
            HostSocket.shutDown(fd)
            return
        }
        send(.signal(number))
    }

    /// Reads frames until the session ends; returns the exit status.
    func run() async -> Int32 {
        Thread.detachNewThread { [self] in readLoop() }
        let status = await finished.wait()
        writer.withLock { closed in
            if !closed {
                closed = true
                HostSocket.close(fd)
            }
        }
        return status
    }

    /// The lines that explain a start that ended before the agent ran;
    /// nil once the agent started.
    func failureWords() -> [String]? {
        state.withLock { $0.started || $0.gaveUp == false ? nil : Array($0.said.suffix(3)) }
    }

    /// What the holder said once the agent had the screen, for after the
    /// agent's end: work that could not be brought home is one of these.
    var lateNotes: [String] { state.withLock { $0.late } }

    /// Reports `line` and keeps it while the agent has not started.
    private func say(_ line: String) {
        report(line)
        state.withLock { state in
            guard state.started == false else { return }
            state.said.append(line)
            if state.said.count > 8 { state.said.removeFirst() }
        }
    }

    private func giveUp() {
        state.withLock { if $0.started == false { $0.gaveUp = true } }
        finished.signal(MicroVMExit.couldNotEstablish)
    }

    func restoreTerminal() {
        guard var saved = state.withLock({ $0.savedTerminal }) else { return }
        _ = tcsetattr(STDIN_FILENO, TCSANOW, &saved)
    }

    private func readLoop() {
        var decoder = BoxAttachFrame.Decoder()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        reading: while true {
            let count = readSome(fd, &buffer)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            decoder.feed(Array(buffer[0..<count]))
            while true {
                guard case .success(let decoded) = decoder.next() else { break reading }
                guard let frame = decoded else { break }
                switch frame {
                case .note(let line):
                    // Notes and refusals carry guest-made text (file names,
                    // init output): no control character reaches the terminal.
                    let text = BoxGuestInitOutput.printable(String(decoding: line, as: UTF8.self), keepingNewlines: true)
                    // The joining agent's start line reads as rv's own.
                    if BoxSeatLines.isStartLine(text) {
                        try? FileHandle.standardError.write(contentsOf: Data("\(text)\n".utf8))
                    } else if state.withLock({ $0.started }) == false {
                        say(text)
                    } else {
                        // The screen is the agent's now: a note written over
                        // it lands in its input box (23 Dec 2026).
                        state.withLock { state in
                            state.late.append(text)
                            if state.late.count > 8 { state.late.removeFirst() }
                        }
                    }
                case .refused(let line):
                    say(BoxGuestInitOutput.printable(String(decoding: line, as: UTF8.self), keepingNewlines: true))
                    giveUp()
                    return
                case .started:
                    guard writeHandshake() else {
                        giveUp()
                        return
                    }
                    beginRelaying()
                    if terminal { report(BoxSeatLines.agentStarting) }
                    send(.proceed)
                case .reattached:
                    guard writeHandshake() else {
                        finished.signal(MicroVMExit.couldNotEstablish)
                        return
                    }
                    beginRelaying()
                    if terminal { sendSize() }
                case .stdout(let bytes):
                    if terminal { state.withLock { $0.modes.feed(bytes) } }
                    _ = writeAll(STDOUT_FILENO, bytes)
                case .stderr(let bytes):
                    _ = writeAll(STDERR_FILENO, bytes)
                case .exit(let status):
                    finished.signal(status)
                    return
                case .detached:
                    // Off the agent's alternate screen and mouse modes, so
                    // the shell is not left under the agent's last frame.
                    let leaving = state.withLock { $0.modes.leaving }
                    if leaving.isEmpty == false { _ = writeAll(STDOUT_FILENO, leaving) }
                    restoreTerminal()
                    // Parked: this run stays up, so its rv runtime (proxy,
                    // gateway) keeps serving the agent, and ends with the
                    // agent's exit. rv gives the shell back on the marker;
                    // the hang-up its leaving brings is not the agent's end.
                    signal(SIGHUP, SIG_IGN)
                    _ = writeAll(STDOUT_FILENO, BoxSteppedAway.marker)
                    continue
                default:
                    break reading
                }
            }
        }
        // The holder went away: nothing ran, or the guest died with the VM.
        let started = state.withLock { $0.started }
        if !started {
            say("the box holder closed the connection before the guest command started")
            giveUp()
            return
        }
        finished.signal(128 + SIGKILL)
    }

    /// Tells the supervisor the guest command is about to run.
    private func writeHandshake() -> Bool {
        let first = state.withLock { state -> Bool in
            defer { state.started = true }
            return !state.started
        }
        guard first, let handshake else { return true }
        let ok = writeAll(handshake.descriptor, Array(handshake.nonce.utf8))
        close(handshake.descriptor)
        if !ok { say("cannot write handshake: \(String(cString: strerror(errno)))") }
        return ok
    }

    /// Raw terminal and the stdin pump, once.
    private func beginRelaying() {
        let first = state.withLock { state -> Bool in
            guard !state.relaying else { return false }
            state.relaying = true
            if terminal {
                var attributes = termios()
                guard tcgetattr(STDIN_FILENO, &attributes) == 0 else { return true }
                state.savedTerminal = attributes
                // Full raw mode, output processing included: the guest pty
                // already translated newlines.
                cfmakeraw(&attributes)
                _ = tcsetattr(STDIN_FILENO, TCSANOW, &attributes)
            }
            return true
        }
        guard first else { return }
        Thread.detachNewThread { [self] in pumpInput() }
    }

    private func pumpInput() {
        var keys = BoxDetachKeys()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = readSome(STDIN_FILENO, &buffer)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else {
                if !terminal { send(.stdinClosed) }
                return
            }
            let chunk = Array(buffer[0..<count])
            guard terminal else {
                guard send(.stdin(chunk)) else { return }
                continue
            }
            let (forward, detach) = keys.feed(chunk)
            if !forward.isEmpty, !send(.stdin(forward)) { return }
            if detach {
                send(.detach)
                return
            }
        }
    }
}
