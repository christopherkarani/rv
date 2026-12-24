#if canImport(Darwin)
import Darwin
import Foundation
import Synchronization
import Testing
import RVDomain
import RVIPC
import RVPolicy
@testable import RVService

@Suite(.serialized, .timeLimit(.minutes(3)))
struct UnixSocketListenerTests {
    @Test func listenerOnIsolatedHomeDeniesResetHardAndModesAreOwnerOnly() async throws {
        let home = try makeIsolatedHome("listener")
        defer { try? FileManager.default.removeItem(at: home) }
        let socketURL = try UnixSocketPath.resolve(homeDirectory: home.path)
        let runtime = try isolatedRuntime()
        let listener = UnixSocketListener(
            runtime: runtime,
            watchdog: IdleWatchdog(seconds: 300),
            socketURL: socketURL
        )
        try listener.start()
        defer { listener.stop() }

        #expect(try UnixSocketPath.posixMode(of: socketURL.deletingLastPathComponent()) & 0o777 == 0o700)
        #expect(
            try UnixSocketPath.posixMode(of: socketURL.deletingLastPathComponent().deletingLastPathComponent())
                & 0o777 == 0o700
        )
        #expect(try UnixSocketPath.posixMode(of: socketURL) & 0o777 == 0o600)

        let client = try retryDarwinConnect(path: socketURL.path)
        defer { client.close() }
        let ack = try IPCJSON.decode(HelloAck.self, from: await client.exchange(body: try IPCJSON.encode(Hello())))
        #expect(ack.status == .ok)

        let response = try IPCJSON.decode(
            IPCResponse.self,
            from: await client.exchange(body: try IPCJSON.encode(darwinResetHardRequest()))
        )
        guard case .evaluate(let reply) = response.result else {
            Issue.record("socket evaluate must return evaluate")
            return
        }
        #expect(reply.via == .service)
        guard case .deny(let deny) = reply.result.decision else {
            Issue.record("socket evaluate must deny reset-hard")
            return
        }
        #expect(deny.ruleID.rawValue == "core.git:reset-hard")
    }

    @Test func methodBeforeHelloIsHandshakeRequired() async throws {
        let home = try makeIsolatedHome("unready")
        defer { try? FileManager.default.removeItem(at: home) }
        let socketURL = try UnixSocketPath.resolve(homeDirectory: home.path)
        let listener = UnixSocketListener(
            runtime: try isolatedRuntime(),
            watchdog: IdleWatchdog(seconds: 300),
            socketURL: socketURL
        )
        try listener.start()
        defer { listener.stop() }

        let client = try retryDarwinConnect(path: socketURL.path)
        defer { client.close() }
        let request = IPCRequest(method: .listPacks)
        let response = try IPCJSON.decode(
            IPCResponse.self,
            from: await client.exchange(body: try IPCJSON.encode(request))
        )
        guard case .error(.protocolSkew(.handshakeRequired)) = response.result else {
            Issue.record("pre-hello listPacks must be handshakeRequired, got \(response.result)")
            return
        }
        #expect(response.id == request.id)
    }

    @Test func skewedHelloIsRejected() async throws {
        let home = try makeIsolatedHome("skew")
        defer { try? FileManager.default.removeItem(at: home) }
        let socketURL = try UnixSocketPath.resolve(homeDirectory: home.path)
        let listener = UnixSocketListener(
            runtime: try isolatedRuntime(),
            watchdog: IdleWatchdog(seconds: 300),
            socketURL: socketURL
        )
        try listener.start()
        defer { listener.stop() }

        let client = try retryDarwinConnect(path: socketURL.path)
        defer { client.close() }
        let major = try IPCJSON.decode(
            HelloAck.self,
            from: await client.exchange(
                body: try IPCJSON.encode(
                    Hello(protocolName: ProtocolVersion.name, clientSemver: "99.0.0")
                )
            )
        )
        #expect(major.status == .skew(.majorVersion))

        let proto = try IPCJSON.decode(
            HelloAck.self,
            from: await client.exchange(
                body: try IPCJSON.encode(
                    Hello(protocolName: "rv.ipc.wrong", clientSemver: "1.0.0")
                )
            )
        )
        #expect(proto.status == .skew(.protocolSkew))
    }

    @Test func garbageBodyIsDecodeFailed() async throws {
        let home = try makeIsolatedHome("garbage")
        defer { try? FileManager.default.removeItem(at: home) }
        let socketURL = try UnixSocketPath.resolve(homeDirectory: home.path)
        let listener = UnixSocketListener(
            runtime: try isolatedRuntime(),
            watchdog: IdleWatchdog(seconds: 300),
            socketURL: socketURL
        )
        try listener.start()
        defer { listener.stop() }

        let client = try retryDarwinConnect(path: socketURL.path)
        defer { client.close() }
        _ = try await client.exchange(body: try IPCJSON.encode(Hello()))
        let response = try IPCJSON.decode(
            IPCResponse.self,
            from: await client.exchange(body: Data("not-json".utf8))
        )
        guard case .error(.decodeFailed) = response.result else {
            Issue.record("garbage body must decode-fail, got \(response.result)")
            return
        }
    }

    @Test func oversizedFrameDropsConnection() async throws {
        let home = try makeIsolatedHome("oversize")
        defer { try? FileManager.default.removeItem(at: home) }
        let socketURL = try UnixSocketPath.resolve(homeDirectory: home.path)
        let listener = UnixSocketListener(
            runtime: try isolatedRuntime(),
            watchdog: IdleWatchdog(seconds: 300),
            socketURL: socketURL
        )
        try listener.start()
        defer { listener.stop() }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { Darwin.close(fd) }
        var addr = try DarwinFrameIO.sockaddr(path: socketURL.path)
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(connected == 0)
        var header = UInt32(FrameCodec.maxBodyBytes + 1).bigEndian
        let sent = withUnsafeBytes(of: &header) { Darwin.send(fd, $0.baseAddress, 4, 0) }
        try #require(sent == 4)
        var byte: UInt8 = 0
        let received = Darwin.recv(fd, &byte, 1, 0)
        #expect(received <= 0)
    }

    @Test func stopRemovesSocketFile() async throws {
        let home = try makeIsolatedHome("stop")
        defer { try? FileManager.default.removeItem(at: home) }
        let socketURL = try UnixSocketPath.resolve(homeDirectory: home.path)
        let listener = UnixSocketListener(
            runtime: try isolatedRuntime(),
            watchdog: IdleWatchdog(seconds: 300),
            socketURL: socketURL
        )
        try listener.start()
        #expect(FileManager.default.fileExists(atPath: socketURL.path))
        listener.stop()
        #expect(FileManager.default.fileExists(atPath: socketURL.path) == false)
    }

    @Test func sockaddrRejectsPathTooLong() {
        let long = "/" + String(repeating: "x", count: 200)
        #expect(throws: DarwinFrameError.pathTooLong) {
            _ = try DarwinFrameIO.sockaddr(path: long)
        }
    }

    @Test func rvdProcessDeniesResetHard() async throws {
        let rvd = try #require(findDarwinRVDExecutable(), "rvd binary must be built")
        let home = try makeIsolatedHome("rvd-proc")
        defer { try? FileManager.default.removeItem(at: home) }
        let socketURL = try UnixSocketPath.resolve(homeDirectory: home.path)
        let process = Process()
        process.executableURL = rvd
        process.arguments = ["--idle-exit-seconds", "30"]
        process.environment = [
            "HOME": home.path,
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "",
        ]
        let stderr = Pipe()
        process.standardError = stderr
        process.standardOutput = Pipe()
        try process.run()
        defer { end(process) }

        let client = try connectOnceUp(process, stderr: stderr, path: socketURL.path)
        defer { client.close() }
        let ack = try IPCJSON.decode(HelloAck.self, from: await client.exchange(body: try IPCJSON.encode(Hello())))
        #expect(ack.status == .ok)
        let response = try IPCJSON.decode(
            IPCResponse.self,
            from: await client.exchange(body: try IPCJSON.encode(darwinResetHardRequest()))
        )
        guard case .evaluate(let reply) = response.result else {
            Issue.record("rvd evaluate must return evaluate")
            return
        }
        guard case .deny(let deny) = reply.result.decision else {
            Issue.record("rvd must deny reset-hard")
            return
        }
        #expect(deny.ruleID.rawValue == "core.git:reset-hard")
        #expect(try UnixSocketPath.posixMode(of: socketURL) & 0o777 == 0o600)
    }

    /// Kills a started rvd and waits a bounded time for it to be gone.
    /// Never `Process.waitUntilExit`: it waits on this thread's run loop,
    /// which after an `await` need not be the thread that started the child.
    /// It held a CI run until its time limit, the child already gone, as it
    /// did a local one (`FileLockHolder`).
    private func end(_ process: Process) {
        guard process.isRunning else { return }
        _ = Darwin.kill(process.processIdentifier, SIGKILL)
        let deadline = ContinuousClock.now + .seconds(10)
        while process.isRunning, ContinuousClock.now < deadline {
            Darwin.usleep(20_000)
        }
    }

    /// Connects once the rvd that was just started listens. A slow Mac needs
    /// seconds to check and load a freshly copied binary, so this waits as
    /// long as rvd is alive, up to a minute. An rvd that exits instead fails
    /// at once, with what it wrote to stderr.
    private func connectOnceUp(_ process: Process, stderr: Pipe, path: String) throws -> DarwinEvaluateClient {
        let deadline = ContinuousClock.now + .seconds(60)
        while true {
            do {
                return try retryDarwinConnect(path: path, attempts: 1)
            } catch {
                if process.isRunning == false {
                    let said = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    Issue.record("rvd exited with \(process.terminationStatus) before it listened; stderr: \(said)")
                    throw error
                }
                guard ContinuousClock.now < deadline else { throw error }
            }
        }
    }

    /// What a started rvd writes to stderr, up to `phrase`: as long as it is
    /// alive, up to a minute, as in `connectOnceUp`.
    private func whatItSays(_ process: Process, stderr: Pipe, until phrase: String) -> String {
        let deadline = ContinuousClock.now + .seconds(60)
        var said = Data()
        while String(decoding: said, as: UTF8.self).contains(phrase) == false, ContinuousClock.now < deadline {
            let wasRunning = process.isRunning
            var waiting = pollfd(fd: stderr.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            if Darwin.poll(&waiting, 1, 100) > 0 {
                let more = stderr.fileHandleForReading.availableData
                if more.isEmpty { break }
                said.append(more)
            } else if wasRunning == false {
                break
            }
        }
        return String(decoding: said, as: UTF8.self)
    }

    @Test func rvdProcessWithUnsetHomeExitsOne() async throws {
        let rvd = try #require(findDarwinRVDExecutable(), "rvd binary must be built")
        let process = Process()
        process.executableURL = rvd
        process.arguments = []
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "HOME")
        process.environment = environment
        let stderr = Pipe()
        process.standardError = stderr
        process.standardOutput = Pipe()
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 1)
        let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(err.contains("HOME is required"))
    }

    /// stdout is a pipe nobody reads: the version write must fail with
    /// EPIPE (SIGPIPE ignored) and rvd must say so with its exit status,
    /// not die of the signal and not exit 0 having printed nothing.
    @Test func rvdVersionToAClosedPipeExitsOne() async throws {
        let rvd = try #require(findDarwinRVDExecutable(), "rvd binary must be built")
        let home = try makeIsolatedHome("ver")
        defer { try? FileManager.default.removeItem(at: home) }
        let process = Process()
        process.executableURL = rvd
        process.arguments = ["--version"]
        process.environment = ["HOME": home.path]
        let stdout = Pipe()
        try stdout.fileHandleForReading.close()
        process.standardOutput = stdout
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationReason == .exit, "rvd must not die of SIGPIPE")
        #expect(process.terminationStatus == 1)
    }

    /// The stderr twin: no HOME, so rvd writes its refusal to a stderr pipe
    /// nobody reads. It must still exit 1 by code, not die of SIGPIPE.
    @Test func rvdRefusalToAClosedStderrPipeExitsOne() async throws {
        let rvd = try #require(findDarwinRVDExecutable(), "rvd binary must be built")
        let process = Process()
        process.executableURL = rvd
        process.arguments = []
        process.environment = [:]
        let stderr = Pipe()
        try stderr.fileHandleForReading.close()
        process.standardError = stderr
        process.standardOutput = Pipe()
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationReason == .exit, "rvd must not die of SIGPIPE")
        #expect(process.terminationStatus == 1)
    }

    /// On macOS XPC is the production transport: a socket base the daemon
    /// refuses (group-writable `~/.config`) must not take XPC down with it.
    @Test func rvdProcessContinuesWithXPCWhenTheSocketBaseIsRefused() async throws {
        let rvd = try #require(findDarwinRVDExecutable(), "rvd binary must be built")
        let home = try makeIsolatedHome("gw")
        defer { try? FileManager.default.removeItem(at: home) }
        let config = home.appendingPathComponent(".config", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o770], ofItemAtPath: config.path)
        let process = Process()
        process.executableURL = rvd
        process.environment = [
            "HOME": home.path,
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "",
        ]
        let stderr = Pipe()
        process.standardError = stderr
        process.standardOutput = Pipe()
        try process.run()
        defer { end(process) }
        let said = whatItSays(process, stderr: stderr, until: "continuing with XPC only")
        // Time to go down after it, if it were to.
        Darwin.usleep(1_500_000)
        let survived = process.isRunning
        end(process)
        let err = said + String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(survived, "rvd must keep running without its Unix socket; stderr: \(err)")
        #expect(err.contains("rvd: unix socket unavailable"))
        #expect(err.contains("continuing with XPC only"))
        #expect(err.contains("launch failed") == false)
    }

    /// A rebuilt/upgraded rvd on disk leaves the old process serving replies
    /// every client rejects (cdhash pin). The stale daemon must exit after
    /// its next request so launchd starts the new binary. The copy also has
    /// no `rv_RVPacks.bundle` beside it: it must answer, not trap.
    @Test func rvdProcessExitsAfterItsBinaryIsReplaced() async throws {
        let built = try #require(findDarwinRVDExecutable(), "rvd binary must be built")
        let home = try makeIsolatedHome("swap")
        defer { try? FileManager.default.removeItem(at: home) }
        let binDir = home.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let rvd = binDir.appendingPathComponent("rvd")
        try FileManager.default.copyItem(at: built, to: rvd)
        let socketURL = try UnixSocketPath.resolve(homeDirectory: home.path)
        let process = Process()
        process.executableURL = rvd
        process.environment = [
            "HOME": home.path,
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "",
        ]
        let stderr = Pipe()
        process.standardError = stderr
        process.standardOutput = Pipe()
        try process.run()
        defer { end(process) }

        let first = try connectOnceUp(process, stderr: stderr, path: socketURL.path)
        defer { first.close() }
        let ack = try IPCJSON.decode(HelloAck.self, from: await first.exchange(body: try IPCJSON.encode(Hello())))
        #expect(ack.status == .skew(.corePacksUnavailable))
        Darwin.usleep(200_000)
        #expect(process.isRunning)

        let staged = binDir.appendingPathComponent("rvd.new")
        try Data("replacement".utf8).write(to: staged)
        _ = try FileManager.default.replaceItemAt(rvd, withItemAt: staged)

        let second = try retryDarwinConnect(path: socketURL.path, attempts: 80)
        defer { second.close() }
        _ = try? await second.exchange(body: try IPCJSON.encode(Hello()))
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning, Date() < deadline {
            Darwin.usleep(50_000)
        }
        #expect(process.isRunning == false)
        if process.isRunning == false {
            #expect(process.terminationStatus == 0)
        }
    }

    /// A same-user client that sends a request and closes before rvd sets
    /// up its connection is closed, and the listener keeps serving. Darwin
    /// refuses every option on a socket whose peer is gone, so the refused
    /// `SO_RCVTIMEO` closes it. This test cannot go red on the reply's send
    /// flags: an accepted socket inherits `SO_NOSIGPIPE` from the listening
    /// socket, which `openStream` sets, so even with that close removed and
    /// flags 0 the reply's EPIPE raised no signal (measured on Darwin 27).
    /// `repliesPassMSGNOSIGNAL` covers the flags.
    @Test func aClientGoneBeforeItsReplyIsClosedAndTheListenerKeepsServing() async throws {
        let home = try makeIsolatedHome("pipe")
        defer { try? FileManager.default.removeItem(at: home) }
        let socketURL = try UnixSocketPath.resolve(homeDirectory: home.path)
        let gate = FirstAcceptGate()
        let listener = UnixSocketListener(
            runtime: try isolatedRuntime(),
            watchdog: IdleWatchdog(seconds: 300),
            socketURL: socketURL,
            limits: .standard,
            afterAccept: { gate.hold() }
        )
        try listener.start()
        defer { listener.stop() }

        var header = Data(count: 4)
        let hello = try IPCJSON.encode(Hello())
        header.withUnsafeMutableBytes { $0.storeBytes(of: UInt32(hello.count).bigEndian, as: UInt32.self) }
        let frame = header + hello
        var addr = try DarwinFrameIO.sockaddr(path: socketURL.path)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(connected == 0)
        let sent = frame.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, frame.count, 0) }
        Darwin.close(fd)
        try #require(sent == frame.count)
        gate.release()

        let client = try retryDarwinConnect(path: socketURL.path)
        defer { client.close() }
        let data = try #require(await sendWithin(seconds: 10, client, body: hello).data)
        #expect(try IPCJSON.decode(HelloAck.self, from: data).status == .ok)
    }

    /// Replies never rely on the socket's `SO_NOSIGPIPE` alone: a flags-0
    /// send on a gone peer whose socket lacks it ends the whole process.
    @Test func repliesPassMSGNOSIGNAL() {
        #expect(DarwinFrameIO.sendFlags & Int32(MSG_NOSIGNAL) != 0)
    }

    @Test func concurrentConnectionsAreBothServed() async throws {
        let home = try makeIsolatedHome("conc")
        defer { try? FileManager.default.removeItem(at: home) }
        let socketURL = try UnixSocketPath.resolve(homeDirectory: home.path)
        let listener = UnixSocketListener(
            runtime: try isolatedRuntime(),
            watchdog: IdleWatchdog(seconds: 300),
            socketURL: socketURL
        )
        try listener.start()
        defer { listener.stop() }

        let first = try retryDarwinConnect(path: socketURL.path)
        defer { first.close() }
        let firstAck = try IPCJSON.decode(
            HelloAck.self,
            from: await first.exchange(body: try IPCJSON.encode(Hello()))
        )
        #expect(firstAck.status == .ok)

        // The first connection now parks its serve loop in recv. A second
        // connection must still be accepted and answered: serving on the
        // serial accept queue would starve it behind the first connection.
        let second = try retryDarwinConnect(path: socketURL.path)
        defer { second.close() }
        let box = ReplyBox()
        let done = DispatchSemaphore(value: 0)
        let held = UncheckedClient(second)
        Thread.detachNewThread {
            box.data = try? held.client.send(body: (try? IPCJSON.encode(Hello())) ?? Data())
            done.signal()
        }
        guard await signaled(done, within: 10), let data = box.data else {
            Issue.record("second concurrent connection was not served within 10s")
            return
        }
        let secondAck = try IPCJSON.decode(HelloAck.self, from: data)
        #expect(secondAck.status == .ok)
    }

    @Test func doubleStartThrowsAndFirstListenerKeepsServing() async throws {
        let home = try makeIsolatedHome("dbl")
        defer { try? FileManager.default.removeItem(at: home) }
        let socketURL = try UnixSocketPath.resolve(homeDirectory: home.path)
        let listener = UnixSocketListener(
            runtime: try isolatedRuntime(),
            watchdog: IdleWatchdog(seconds: 300),
            socketURL: socketURL
        )
        try listener.start()
        defer { listener.stop() }

        #expect(throws: DarwinFrameError.alreadyStarted) {
            try listener.start()
        }

        let client = try retryDarwinConnect(path: socketURL.path)
        defer { client.close() }
        let ack = try IPCJSON.decode(HelloAck.self, from: await client.exchange(body: try IPCJSON.encode(Hello())))
        #expect(ack.status == .ok)
    }

    /// rvd binds before its startup backoff wait and accepts after it: a
    /// client meanwhile connects (the backlog queues it) and waits for a
    /// reply, which hooks read as a slow rvd, never an absent one.
    @Test func boundButNotAcceptingQueuesClientsUntilAccepting() async throws {
        let home = try makeIsolatedHome("hold")
        defer { try? FileManager.default.removeItem(at: home) }
        let socketURL = try UnixSocketPath.resolve(homeDirectory: home.path)
        let listener = UnixSocketListener(
            runtime: try isolatedRuntime(),
            watchdog: IdleWatchdog(seconds: 300),
            socketURL: socketURL
        )
        try listener.bind()
        defer { listener.stop() }

        let client = try retryDarwinConnect(path: socketURL.path)
        defer { client.close() }
        let box = OutcomeBox()
        let done = DispatchSemaphore(value: 0)
        let held = UncheckedClient(client)
        let hello = try IPCJSON.encode(Hello())
        Thread.detachNewThread {
            box.set((try? held.client.send(body: hello)).map(SendOutcome.reply) ?? .hungUp)
            done.signal()
        }
        #expect(await signaled(done, within: 1.5) == false, "nothing answers before accepting")
        listener.startAccepting()
        #expect(await signaled(done, within: 5))
        let data = try #require(box.get()?.data)
        #expect(try IPCJSON.decode(HelloAck.self, from: data).status == .ok)
    }

    /// After a backoff wait, connections that queued during it are hung up,
    /// not served late; a client connecting once rvd accepts is served.
    @Test func droppedQueuedClientsAreHungUpAndLaterOnesServed() async throws {
        let home = try makeIsolatedHome("drop")
        defer { try? FileManager.default.removeItem(at: home) }
        let socketURL = try UnixSocketPath.resolve(homeDirectory: home.path)
        let listener = UnixSocketListener(
            runtime: try isolatedRuntime(),
            watchdog: IdleWatchdog(seconds: 300),
            socketURL: socketURL
        )
        try listener.bind()
        defer { listener.stop() }

        let client = try retryDarwinConnect(path: socketURL.path)
        defer { client.close() }
        let box = OutcomeBox()
        let done = DispatchSemaphore(value: 0)
        let held = UncheckedClient(client)
        let hello = try IPCJSON.encode(Hello())
        Thread.detachNewThread {
            box.set((try? held.client.send(body: hello)).map(SendOutcome.reply) ?? .hungUp)
            done.signal()
        }
        #expect(await signaled(done, within: 0.5) == false, "nothing answers before accepting")
        listener.dropQueued()
        listener.startAccepting()
        #expect(await signaled(done, within: 5))
        #expect(box.get() == .hungUp)

        let later = try retryDarwinConnect(path: socketURL.path)
        defer { later.close() }
        #expect(try IPCJSON.decode(HelloAck.self, from: try await later.exchange(body: hello)).status == .ok)
    }

    /// A listener stopped while still bound but not accepting (rvd exiting
    /// during its backoff wait) cancels cleanly and removes its socket.
    @Test func stopWhileNotAcceptingRemovesTheSocket() async throws {
        let home = try makeIsolatedHome("holdstop")
        defer { try? FileManager.default.removeItem(at: home) }
        let socketURL = try UnixSocketPath.resolve(homeDirectory: home.path)
        let listener = UnixSocketListener(
            runtime: try isolatedRuntime(),
            watchdog: IdleWatchdog(seconds: 300),
            socketURL: socketURL
        )
        try listener.bind()
        #expect(FileManager.default.fileExists(atPath: socketURL.path))
        listener.stop()
        #expect(FileManager.default.fileExists(atPath: socketURL.path) == false)
    }

    @Test func stopWithoutStartRemovesNothing() async throws {
        let home = try makeIsolatedHome("nostart")
        defer { try? FileManager.default.removeItem(at: home) }
        let socketURL = try UnixSocketPath.resolve(homeDirectory: home.path)
        try FileManager.default.createDirectory(
            at: socketURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("not-ours".utf8).write(to: socketURL)
        let listener = UnixSocketListener(
            runtime: try isolatedRuntime(),
            watchdog: IdleWatchdog(seconds: 300),
            socketURL: socketURL
        )
        listener.stop()
        #expect(FileManager.default.fileExists(atPath: socketURL.path))
        #expect(try Data(contentsOf: socketURL) == Data("not-ours".utf8))
    }

    @Test func silentIdleConnectionDoesNotDelaySecondClient() async throws {
        let home = try makeIsolatedHome("idle")
        defer { try? FileManager.default.removeItem(at: home) }
        let socketURL = try UnixSocketPath.resolve(homeDirectory: home.path)
        let listener = UnixSocketListener(
            runtime: try isolatedRuntime(),
            watchdog: IdleWatchdog(seconds: 300),
            socketURL: socketURL
        )
        try listener.start()
        defer { listener.stop() }

        // Connected, never sends a byte: its serve loop parks in recv.
        let idle = try retryDarwinConnect(path: socketURL.path)
        defer { idle.close() }
        let second = try retryDarwinConnect(path: socketURL.path)
        defer { second.close() }
        let started = Date()
        let data = try #require(await sendWithin(seconds: 5, second, body: try IPCJSON.encode(Hello())).data)
        #expect(Date().timeIntervalSince(started) < 2)
        #expect(try IPCJSON.decode(HelloAck.self, from: data).status == .ok)
    }

    /// A caller is waiting on every reply, so the listener serves at
    /// user-initiated QoS: at the default QoS it queues behind the
    /// process's other default-QoS tasks, for seconds when they keep
    /// every core busy.
    @Test func acceptAndServeRunAtUserInitiatedQoS() async throws {
        let home = try makeIsolatedHome("qos")
        defer { try? FileManager.default.removeItem(at: home) }
        let socketURL = try UnixSocketPath.resolve(homeDirectory: home.path)
        let accepted = QoSBox()
        let listener = UnixSocketListener(
            runtime: try isolatedRuntime(),
            watchdog: IdleWatchdog(seconds: 300),
            socketURL: socketURL,
            limits: .standard,
            afterAccept: { accepted.set(qos_class_self()) }
        )
        try listener.start()
        defer { listener.stop() }

        let client = try retryDarwinConnect(path: socketURL.path)
        defer { client.close() }
        let ack = try IPCJSON.decode(HelloAck.self, from: await client.exchange(body: try IPCJSON.encode(Hello())))
        #expect(ack.status == .ok)
        #expect(accepted.get() == QOS_CLASS_USER_INITIATED)
    }

    @Test func idleConnectionIsClosedAfterReceiveTimeout() async throws {
        let home = try makeIsolatedHome("rcvto")
        defer { try? FileManager.default.removeItem(at: home) }
        let socketURL = try UnixSocketPath.resolve(homeDirectory: home.path)
        let listener = UnixSocketListener(
            runtime: try isolatedRuntime(),
            watchdog: IdleWatchdog(seconds: 300),
            socketURL: socketURL,
            limits: UnixConnectionLimits(maxConnections: 4, receiveTimeoutSeconds: 1)
        )
        try listener.start()
        defer { listener.stop() }

        let client = try retryDarwinConnect(path: socketURL.path)
        defer { client.close() }
        let ack = try #require(await sendWithin(seconds: 5, client, body: try IPCJSON.encode(Hello())).data)
        #expect(try IPCJSON.decode(HelloAck.self, from: ack).status == .ok)
        // Idle past the receive timeout: the listener must hang up.
        try await Task.sleep(for: .seconds(2))
        #expect(await sendWithin(seconds: 5, client, body: try IPCJSON.encode(Hello())) == .hungUp)
    }

    @Test func connectionsBeyondCapAreClosedAndSlotsAreReleased() async throws {
        let home = try makeIsolatedHome("cap")
        defer { try? FileManager.default.removeItem(at: home) }
        let socketURL = try UnixSocketPath.resolve(homeDirectory: home.path)
        let listener = UnixSocketListener(
            runtime: try isolatedRuntime(),
            watchdog: IdleWatchdog(seconds: 300),
            socketURL: socketURL,
            limits: UnixConnectionLimits(maxConnections: 1, receiveTimeoutSeconds: 30)
        )
        try listener.start()
        defer { listener.stop() }

        let first = try retryDarwinConnect(path: socketURL.path)
        defer { first.close() }
        let ack = try #require(await sendWithin(seconds: 5, first, body: try IPCJSON.encode(Hello())).data)
        #expect(try IPCJSON.decode(HelloAck.self, from: ack).status == .ok)

        let over = try retryDarwinConnect(path: socketURL.path)
        defer { over.close() }
        #expect(await sendWithin(seconds: 5, over, body: try IPCJSON.encode(Hello())) == .hungUp)

        // Closing the first connection frees its slot for a later client.
        first.close()
        var recovered = false
        for _ in 0..<40 where recovered == false {
            let next = try retryDarwinConnect(path: socketURL.path)
            if let data = await sendWithin(seconds: 5, next, body: try IPCJSON.encode(Hello())).data,
               (try? IPCJSON.decode(HelloAck.self, from: data))?.status == .ok {
                recovered = true
            }
            next.close()
            if recovered == false { try await Task.sleep(for: .milliseconds(50)) }
        }
        #expect(recovered)
    }

    @Test func skewedHelloKeepsHandshakeClosedThenRecovers() async throws {
        let home = try makeIsolatedHome("skrec")
        defer { try? FileManager.default.removeItem(at: home) }
        let socketURL = try UnixSocketPath.resolve(homeDirectory: home.path)
        let listener = UnixSocketListener(
            runtime: try isolatedRuntime(),
            watchdog: IdleWatchdog(seconds: 300),
            socketURL: socketURL
        )
        try listener.start()
        defer { listener.stop() }

        let client = try retryDarwinConnect(path: socketURL.path)
        defer { client.close() }
        let skew = try IPCJSON.decode(
            HelloAck.self,
            from: await client.exchange(
                body: try IPCJSON.encode(
                    Hello(protocolName: ProtocolVersion.name, clientSemver: "99.0.0")
                )
            )
        )
        #expect(skew.status == .skew(.majorVersion))

        // The skewed hello must not open the handshake.
        let early = IPCRequest(method: .listPacks)
        let earlyResponse = try IPCJSON.decode(
            IPCResponse.self,
            from: await client.exchange(body: try IPCJSON.encode(early))
        )
        guard case .error(.protocolSkew(.handshakeRequired)) = earlyResponse.result else {
            Issue.record("post-skew listPacks must be handshakeRequired, got \(earlyResponse.result)")
            return
        }
        #expect(earlyResponse.id == early.id)

        // A valid hello on the same connection recovers it.
        let ack = try IPCJSON.decode(HelloAck.self, from: await client.exchange(body: try IPCJSON.encode(Hello())))
        #expect(ack.status == .ok)
        let late = try IPCJSON.decode(
            IPCResponse.self,
            from: await client.exchange(body: try IPCJSON.encode(IPCRequest(method: .listPacks)))
        )
        guard case .listPacks = late.result else {
            Issue.record("post-hello listPacks must succeed, got \(late.result)")
            return
        }
    }
}

/// Holds the listener's first accepted connection until the test has closed
/// its client; later accepts pass straight through.
private final class FirstAcceptGate: Sendable {
    private let armed = Mutex(true)
    private let gone = DispatchSemaphore(value: 0)

    func hold() {
        let first = armed.withLock { armed in
            defer { armed = false }
            return armed
        }
        if first { _ = gone.wait(timeout: .now() + 10) }
    }

    func release() { gone.signal() }
}

/// Test-only shared box for one reply from a worker thread.
private final class ReplyBox: @unchecked Sendable {
    private let box = Mutex<Data?>(nil)

    var data: Data? {
        get { box.withLock { $0 } }
        set { box.withLock { $0 = newValue } }
    }
}

private struct UncheckedClient: @unchecked Sendable {
    let client: DarwinEvaluateClient

    init(_ client: DarwinEvaluateClient) {
        self.client = client
    }
}

private enum SendOutcome: Equatable, Sendable {
    case reply(Data)
    case hungUp
    case timedOut

    var data: Data? {
        if case .reply(let data) = self { return data }
        return nil
    }
}

/// One request/reply on a worker thread, bounded by `seconds` because the
/// client socket itself has no timeout.
/// Waits off the cooperative pool (see `offPool`).
private func sendWithin(seconds: Double, _ client: DarwinEvaluateClient, body: Data) async -> SendOutcome {
    let held = UncheckedClient(client)
    return await offPool { sendWithinBlocking(seconds: seconds, held.client, body: body) }
}

private func sendWithinBlocking(seconds: Double, _ client: DarwinEvaluateClient, body: Data) -> SendOutcome {
    let box = OutcomeBox()
    let done = DispatchSemaphore(value: 0)
    let held = UncheckedClient(client)
    Thread.detachNewThread {
        box.set((try? held.client.send(body: body)).map(SendOutcome.reply) ?? .hungUp)
        done.signal()
    }
    guard done.wait(timeout: .now() + seconds) == .success else { return .timedOut }
    return box.get() ?? .hungUp
}

/// Whether `semaphore` is signaled within `seconds`, waiting off the
/// cooperative pool: the listener answers from a `Task` on that pool.
private func signaled(_ semaphore: DispatchSemaphore, within seconds: Double) async -> Bool {
    await offPool { semaphore.wait(timeout: .now() + seconds) == .success }
}

extension DarwinEvaluateClient {
    /// `send(body:)` off the cooperative pool. The listener answers from a
    /// `Task`, so a test blocked in recv on a pool thread can starve it.
    fileprivate func exchange(body: Data) async throws -> Data {
        let held = UncheckedClient(self)
        return try await offPool { try held.client.send(body: body) }
    }
}

private final class QoSBox: Sendable {
    private let box = Mutex<qos_class_t?>(nil)

    func set(_ qos: qos_class_t) { box.withLock { $0 = qos } }
    func get() -> qos_class_t? { box.withLock { $0 } }
}

private final class OutcomeBox: Sendable {
    private let box = Mutex<SendOutcome?>(nil)

    func set(_ outcome: SendOutcome) { box.withLock { $0 = outcome } }
    func get() -> SendOutcome? { box.withLock { $0 } }
}

private func darwinResetHardRequest() -> IPCRequest {
    IPCRequest(
        method: .evaluate(
            EvaluateParams(
                request: EvaluationRequest(
                    command: ShellCommand(rawValue: "git reset --hard"),
                    enabledPacks: dayOnePackIDs
                ),
                clientSemver: ProtocolVersion.serviceSemver
            )
        )
    )
}

/// `/tmp`-rooted fake HOME with a short token: macOS TMPDIR plus a UUID would
/// overflow the 104-byte Darwin `sockaddr_un` budget.
private func makeIsolatedHome(_ label: String) throws -> URL {
    let token = String(UInt32.random(in: .min ... .max), radix: 16)
    let home = URL(fileURLWithPath: "/tmp", isDirectory: true)
        .appendingPathComponent("rvh-\(label)-\(token)", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    return home
}

func findDarwinRVDExecutable() -> URL? {
    if let override = ProcessInfo.processInfo.environment["RV_RVD"] {
        let url = URL(fileURLWithPath: override)
        if FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
    }
    let runner = URL(fileURLWithPath: CommandLine.arguments[0])
    var dir = runner.deletingLastPathComponent()
    for _ in 0..<6 {
        let candidate = dir.appendingPathComponent("rvd")
        if FileManager.default.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
        dir = dir.deletingLastPathComponent()
    }
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let candidate = root.appendingPathComponent(".build/debug/rvd")
    if FileManager.default.isExecutableFile(atPath: candidate.path) {
        return candidate
    }
    return nil
}
#endif
