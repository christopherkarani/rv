#if os(Linux)
import Foundation
import Glibc
import Synchronization
import Testing

@testable import RVIsolation
@testable import RVIsolationCore

/// `rv-isolation-exec --stopped ... --terminal PATH`: how a box's command
/// starts on Linux, stopped in a session of its own that owns the terminal.
@Suite(.serialized) struct SecretRunTerminalLauncherTests {
    /// A pseudo-terminal, with its other end held open as the host holds it.
    private final class Terminal {
        let mainEnd: Int32
        private(set) var held: Int32 = -1
        private(set) var path = ""

        init() throws {
            mainEnd = PlatformPTY.open()
            try #require(mainEnd >= 0)
            try #require(PlatformPTY.grant(mainEnd))
            try #require(PlatformPTY.unlock(mainEnd))
            path = try #require(PlatformPTY.otherEnd(mainEnd))
            held = open(path, O_RDWR | O_NOCTTY | O_CLOEXEC)
            try #require(held >= 0)
        }

        deinit { [mainEnd, held].filter { $0 >= 0 }.forEach { _ = close($0) } }

        /// Everything printed until `end` shows up, or nothing for 20 seconds.
        func output(until end: String) -> String {
            var text = ""
            var bytes = [UInt8](repeating: 0, count: 4096)
            var ready = pollfd(fd: mainEnd, events: Int16(POLLIN), revents: 0)
            while text.contains(end) == false, poll(&ready, 1, 20_000) > 0 {
                let count = read(mainEnd, &bytes, bytes.count)
                guard count > 0 else { break }
                text += String(decoding: bytes[..<count], as: UTF8.self)
            }
            return text
        }
    }

    private func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rv-terminal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.resolvingSymlinksInPath()
    }

    private func facts(_ pid: pid_t) -> ProcFSParse.Stat? {
        guard case .value(let bytes) = ProcFSReader.file("/proc/\(pid)/stat") else { return nil }
        return ProcFSParse.stat(bytes)
    }

    @Test func theLauncherIsToldTheTerminalBeforeTheCommand() throws {
        let floor = try #require(SecretRunLauncher.Floor(keeping: [0, 1, 2]))
        #expect(
            SecretRunLauncher.arguments(
                floor: floor, parent: 4_321, terminal: "/dev/pts/7", executable: "/bin/sh", arguments: ["sh"])
                == ["rv-isolation-exec", "--stopped", "3", "4321", "--terminal", "/dev/pts/7", "--", "/bin/sh", "sh"])
    }

    /// Everything the host records about a runtime is already true while the
    /// child is stopped: its session, its group, the terminal's foreground
    /// group, and no descriptor of rv's.
    @Test(.timeLimit(.minutes(1)))
    func theStoppedChildOwnsTheTerminalAndHoldsNothingOfRvs() throws {
        let terminal = try Terminal()
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        let high = fcntl(ends[0], F_DUPFD, 200)
        try #require(high >= 200)
        defer { [ends[0], ends[1], high].forEach { _ = close($0) } }

        let script = """
            n=3; while [ $n -lt 1024 ]; do [ -e /proc/$$/fd/$n ] && echo "extra $n"; n=$((n+1)); done
            [ -t 0 ] && [ -t 1 ] && [ -t 2 ] && echo "terminal $(tty)"
            pwd -P; echo "self $$"; touch ran; echo finished; exec sleep 300
            """
        let pid = try SecretRunProcess.spawnSuspended(
            executable: "/bin/sh", arguments: ["sh", "-c", script], environment: ["PATH=/usr/bin:/bin"],
            descriptors: [:], terminal: terminal.path, workingDirectory: folder.path
        ).get()
        defer { SecretRunProcess.discard(pid) }

        let stopped = try #require(facts(pid))
        #expect(stopped.state == UInt8(ascii: "T"))
        #expect(stopped.group == UInt32(pid))
        #expect(getsid(pid) == pid)
        var foreground: pid_t = 0
        #expect(ioctl(terminal.mainEnd, UInt(TIOCGPGRP), &foreground) == 0 && foreground == pid)
        guard case .value(let names) = ProcFSReader.directory("/proc/\(pid)/fd") else {
            Issue.record("the child's descriptors are unreadable")
            return
        }
        #expect(names.compactMap { Int($0) }.sorted() == [0, 1, 2])
        for number in 0...2 {
            guard case .value(let target) = ProcFSReader.link("/proc/\(pid)/fd/\(number)") else {
                Issue.record("descriptor \(number) is unreadable")
                continue
            }
            #expect(target == terminal.path)
        }
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("ran").path) == false)
        let captured = try #require(ProcessGroupRecovery.capture(pid: pid))

        #expect(kill(pid, SIGCONT) == 0)
        let output = terminal.output(until: "finished")
        #expect(output.contains("extra") == false, "\(output)")
        #expect(output.contains("terminal \(terminal.path)"), "\(output)")
        #expect(output.contains(folder.path), "\(output)")
        #expect(output.contains("self \(pid)"), "\(output)")
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("ran").path))
        #expect(ProcessGroupRecovery.capture(pid: pid) == captured)
    }

    /// The host's threads come and go. Only a child that is still stopped
    /// ends with the one that started it.
    @Test(.timeLimit(.minutes(1)))
    func theCommandOutlivesTheThreadThatStartedIt() throws {
        let terminal = try Terminal()
        let path = terminal.path
        let started = Started()
        let thread = Thread {
            let result = SecretRunProcess.spawnSuspended(
                executable: "/bin/sh", arguments: ["sh", "-c", "echo running; exec sleep 300"],
                environment: ["PATH=/usr/bin:/bin"], descriptors: [:], terminal: path)
            if case .success(let pid) = result { kill(pid, SIGCONT) }
            started.fill(result)
        }
        thread.start()
        let pid = try started.wait().get()
        defer { SecretRunProcess.discard(pid) }
        #expect(terminal.output(until: "running").contains("running"))
        while thread.isFinished == false { usleep(1_000) }
        usleep(200_000)
        let state = try #require(facts(pid)).state
        #expect(state != UInt8(ascii: "Z") && state != UInt8(ascii: "T"))
    }

    /// Nothing would ever continue a session whose rv died while it was
    /// stopped, so it ends then, and the command never runs.
    @Test(.timeLimit(.minutes(1)))
    func aStoppedChildEndsWithTheProcessThatStartedIt() throws {
        let launcher = try #require(SecretRunLauncher.path())
        let terminal = try Terminal()
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let host = Process()
        host.executableURL = URL(fileURLWithPath: "/bin/sh")
        // The stand-in for rv: it starts the launcher, waits for its stop
        // ("T"), and exits.
        host.arguments = [
            "-c",
            """
            "$1" --stopped 3 $$ --terminal "$2" -- /bin/sh sh -c 'touch "$0"' "$3/ran" &
            until grep -q '^State:.T' /proc/$!/status; do sleep 0.05; done
            echo $! > "$3/pid"
            """, "sh", launcher, terminal.path, folder.path,
        ]
        host.environment = ["PATH": "/usr/bin:/bin"]
        try host.run()
        host.waitUntilExit()
        #expect(host.terminationStatus == 0)
        let text = try String(contentsOf: folder.appendingPathComponent("pid"), encoding: .utf8)
        let pid = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        let end = ContinuousClock.now + .seconds(10)
        // Gone, or dead and not yet reaped by whoever adopted it.
        func alive() -> Bool { facts(pid).map { $0.state != UInt8(ascii: "Z") } ?? false }
        while alive(), ContinuousClock.now < end { usleep(10_000) }
        #expect(alive() == false)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("ran").path) == false)
    }

    /// A terminal that is not there, is not one, or is another session's is
    /// not taken: the launcher refuses, and the command never runs.
    @Test(.timeLimit(.minutes(1)))
    func aTerminalThatCannotBeTakenMeansNoCommand() throws {
        func start(_ path: String) -> Result<pid_t, SecretRunRefusal> {
            SecretRunProcess.spawnSuspended(
                executable: "/bin/sh", arguments: ["sh"], environment: [], descriptors: [:], terminal: path)
        }
        let refused = Result<pid_t, SecretRunRefusal>.failure(
            .spawnFailed("the launcher refused to start it (exit 125)"))
        #expect(start("/dev/null") == refused)
        #expect(start("/dev/pts/not-there") == refused)
        #expect(start("pts/0") == refused)

        let terminal = try Terminal()
        let owner = try start(terminal.path).get()
        defer { SecretRunProcess.discard(owner) }
        #expect(start(terminal.path) == refused)
        #expect(getsid(owner) == owner)
    }

    @Test func aFolderThatIsNotThereMeansNoCommand() {
        let result = SecretRunProcess.spawnSuspended(
            executable: "/bin/sh", arguments: ["sh"], environment: [], descriptors: [0: 0, 1: 1, 2: 2],
            workingDirectory: "/rv/not/there")
        #expect(result == .failure(.spawnFailed("No such file or directory")))
    }
}

/// One result handed from the thread that made it to the test.
private final class Started: Sendable {
    private let result = Mutex<Result<pid_t, SecretRunRefusal>?>(nil)
    private let ready = DispatchSemaphore(value: 0)

    func fill(_ value: Result<pid_t, SecretRunRefusal>) {
        result.withLock { $0 = value }
        ready.signal()
    }

    func wait() -> Result<pid_t, SecretRunRefusal> {
        guard ready.wait(timeout: .now() + 30) == .success else { return .failure(.spawnFailed("no answer")) }
        return result.withLock { $0 } ?? .failure(.spawnFailed("no answer"))
    }
}
#endif
