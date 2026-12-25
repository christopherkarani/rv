import Foundation
import Glibc
import RVBoxHost
import Synchronization

/// One running Firecracker, behind ``FirecrackerLimits``: this process
/// starts `rv-isolation-exec`, which starts Firecracker as its child and
/// stays as its connector. Both are one process group, and both end when
/// this process does, however it does.
package final class FirecrackerProcess: Sendable {
    package enum Failure: Error, Equatable, Sendable, CustomStringConvertible {
        case invalid(FirecrackerMachine.Invalid)
        case configurationNotWritten(String)
        case launchFailed(String)

        package var description: String {
            switch self {
            case .invalid(let what): "its configuration is not valid (\(what))"
            case .configurationNotWritten(let path): "cannot write \(path)"
            case .launchFailed(let why): why
            }
        }
    }

    /// The helper's, and its group's. Nil once it ended.
    private let group: Mutex<pid_t?>
    private let ended = OneShotStatus()
    private let output = CapturedOutput()

    private init(group: pid_t) {
        self.group = Mutex(group)
    }

    /// Writes the machine's configuration for the owner alone and starts
    /// it. The configuration's folder must be the box's own. `held` stays
    /// open, as its stdin, until every process of the VM ended.
    package static func start(
        _ machine: FirecrackerMachine, limits: FirecrackerLimits, id: String, holding held: Int32? = nil
    ) async -> Result<FirecrackerProcess, Failure> {
        let data: Data
        switch machine.configuration() {
        case .failure(let invalid): return .failure(.invalid(invalid))
        case .success(let built): data = built
        }
        let path = limits.configuration
        // unsafe: open gets the path as a C string that lives for the call.
        let descriptor = unsafe open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return .failure(.configurationNotWritten(path)) }
        let written = writeAll(descriptor, Array(data))
        guard HostSocket.close(descriptor) == 0, written else { return .failure(.configurationNotWritten(path)) }
        return await launch(limits.helper, limits.arguments(for: machine, id: id, parent: getpid()), holding: held)
    }

    /// The helper ends Firecracker when the thread that started the helper
    /// ends, so that thread lives as long as they do.
    static func launch(
        _ helper: String, _ arguments: [String], holding held: Int32? = nil
    ) async -> Result<FirecrackerProcess, Failure> {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                let console = Pipe()
                let process = Process()
                process.executableURL = URL(fileURLWithPath: helper)
                process.arguments = arguments
                process.environment = [:]
                process.currentDirectoryURL = URL(fileURLWithPath: "/")
                process.standardInput = held.map { FileHandle(fileDescriptor: $0, closeOnDealloc: false) }
                    ?? FileHandle.nullDevice
                process.standardOutput = console
                process.standardError = console
                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: .failure(.launchFailed(String(describing: error))))
                    return
                }
                let started = FirecrackerProcess(group: process.processIdentifier)
                continuation.resume(returning: .success(started))
                started.follow(process, console.fileHandleForReading)
            }
        }
    }

    /// Reads the console until everything that writes to it is gone, which
    /// is when the helper ended: it keeps its end open to the last.
    private func follow(_ process: Process, _ console: FileHandle) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = readSome(console.fileDescriptor, &buffer)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            try? output.write(Data(buffer[0..<count]))
        }
        // Before it is reaped: its number may then be another process's.
        group.withLock { $0 = nil }
        process.waitUntilExit()
        let status = process.terminationStatus
        ended.signal(process.terminationReason == .uncaughtSignal ? 128 + status : status)
    }

    package var isRunning: Bool { group.withLock { $0 != nil } }

    /// The last 16 KiB of the VM's serial console and the helper's own
    /// messages. The guest writes most of it.
    package var console: String { output.text }

    /// Its exit status; 128+n when a signal ended it.
    package func wait() async -> Int32 { await ended.wait() }

    /// Stops the VM where it stands, and lets it go on.
    package func pause() { send(SIGSTOP) }
    package func resume() { send(SIGCONT) }
    /// Ends it at once. ``GuestChannel/powerOff()`` is the clean way.
    package func kill() { send(SIGKILL) }

    private func send(_ number: Int32) {
        group.withLock { if let group = $0 { _ = Glibc.kill(-group, number) } }
    }
}
