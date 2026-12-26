#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Synchronization
import Testing
@testable import RVBoxHost
@testable import RVMicroVMCore

@Suite("Box host pieces", .timeLimit(.minutes(1)))
struct HostPiecesTests {
    private func directory() throws -> String {
        // Short: a unix socket's path holds about a hundred bytes.
        var template = Array("/tmp/rvbh.XXXXXX".utf8CString)
        let made = template.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress!) != nil }
        try #require(made)
        return String(decoding: template.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// What `fd` answers to `text`; empty when the other end only closed.
    private func exchange(_ fd: Int32, _ text: String) -> String {
        _ = writeAll(fd, Array(text.utf8))
        var buffer = [UInt8](repeating: 0, count: 256)
        let count = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
        return count > 0 ? String(decoding: buffer[0..<count], as: UTF8.self) : ""
    }

    /// Echoes one connection after another on a free loopback port.
    private func echoServer() throws -> (port: Int, stop: ListenerStop) {
        for port in 47_300..<47_400 {
            guard let listener = PublishRelay.bindLoopback(port: port) else { continue }
            let stop = ListenerStop()
            Thread.detachNewThread {
                while stop.waitForConnection(listener) {
                    let client = accept(listener, nil, nil)
                    var buffer = [UInt8](repeating: 0, count: 256)
                    let count = buffer.withUnsafeMutableBytes { recv(client, $0.baseAddress, $0.count, 0) }
                    if count > 0 { _ = writeAll(client, Array(buffer[0..<count])) }
                    HostSocket.close(client)
                }
                HostSocket.close(listener)
            }
            return (port, stop)
        }
        throw TimedOut(description: "no free port")
    }

    @Test func aRelayCarriesOnlyThePortsThatAreOpen() throws {
        signal(SIGPIPE, SIG_IGN)
        let folder = try directory()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let server = try echoServer()
        defer { server.stop.fire() }
        let plan = try RelayPlan.make(ports: [server.port], hostDirectory: folder).get()
        let relay = try HostRelay.start(plan).get()
        defer { relay.stop() }
        let socket = try #require(plan.entries.first).hostSocket
        let open = try #require(connectUnix(path: socket))
        #expect(exchange(open, "hello") == "hello")
        HostSocket.close(open)
        relay.setOpen(ports: [])
        let shut = try #require(connectUnix(path: socket))
        #expect(exchange(shut, "hello").isEmpty)
        HostSocket.close(shut)
        relay.stop()
        #expect(connectUnix(path: socket) == nil)
    }

    @Test func aLaneLeadsNowhereUntilItIsOpened() throws {
        signal(SIGPIPE, SIG_IGN)
        let folder = try directory()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let server = try echoServer()
        defer { server.stop.fire() }
        let lanes = try BoxLaneRelay.start(relayDirectory: folder).get()
        defer { lanes.stop() }
        let socket = try #require(BoxLaneRelay.sockets(relayDirectory: folder).first { $0.slot.lane == 0 && $0.slot.slot == 0 }).host
        func answer() throws -> String {
            let fd = try #require(connectUnix(path: socket))
            defer { HostSocket.close(fd) }
            return exchange(fd, "hi")
        }
        #expect(try answer().isEmpty)
        let lease = lanes.open(lane: 0, ports: [server.port])
        #expect(try answer() == "hi")
        lanes.setOpen(false)
        #expect(try answer().isEmpty)
        lanes.setOpen(true)
        #expect(lanes.close(lease) == [server.port])
        #expect(try answer().isEmpty)
    }

    @Test func aSocketPathTooLongForTheKernelIsRefused() throws {
        let path = "/tmp/" + String(repeating: "x", count: 120)
        #expect(connectUnix(path: path) == nil)
        guard case .failure(.pathTooLong(path)) = HostRelay.bindListener(path: path) else {
            Issue.record("bound \(path)")
            return
        }
    }

    @Test func aPortSomeoneServesIsNotTaken() throws {
        let server = try echoServer()
        defer { server.stop.fire() }
        #expect(PublishRelay.bindLoopback(port: server.port) == nil)
    }

    @Test func theKernelNamesTheUserAtTheOtherEnd() throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let listener = try HostRelay.bindListener(path: "\(folder)/s").get()
        defer { HostSocket.close(listener) }
        let client = try #require(connectUnix(path: "\(folder)/s"))
        defer { HostSocket.close(client) }
        let served = accept(listener, nil, nil)
        defer { HostSocket.close(served) }
        #expect(HostSocket.peerUser(served) == getuid())
        // Not a socket: nobody.
        #expect(HostSocket.peerUser(-1) == nil)
    }

    @Test func aSignalArrivesInsteadOfEndingTheProcess() async throws {
        var heard = try #require(HostSignals.stream([SIGUSR1])).makeAsyncIterator()
        kill(getpid(), SIGUSR1)
        #expect(await heard.next() == SIGUSR1)
        kill(getpid(), SIGUSR1)
        #expect(await heard.next() == SIGUSR1)
    }

    @Test func onlyAPrivateFolderHoldsTheSocket() throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        #expect(BoxHolderMain.ownPrivateDirectory("\(folder)/new"))
        try FileManager.default.createSymbolicLink(atPath: "\(folder)/link", withDestinationPath: "\(folder)/new")
        #expect(BoxHolderMain.ownPrivateDirectory("\(folder)/link") == false)
        chmod("\(folder)/new", 0o755)
        #expect(BoxHolderMain.ownPrivateDirectory("\(folder)/new"))
        var info = stat()
        #expect(lstat("\(folder)/new", &info) == 0 && info.st_mode & 0o777 == 0o700)
    }

    // MARK: options

    @Test("--source names rv's copy of the project, for a box alone")
    func sourceOption() throws {
        func options(_ source: String?, boxed: Bool = true) -> Result<RunOptions, MicroVMOptionError> {
            RunOptions.validate(
                root: "/state", image: "ghcr.io/christopherkarani/rv-agent@sha256:" + String(repeating: "a", count: 64),
                workspace: "/work/app", cpus: 2, memoryMiB: 2048, relayPorts: [], forwardedEnvironment: [],
                command: ["/bin/true"], handshakeDescriptor: nil, nonce: nil, hostCPUs: 4, hostMemoryMiB: 8192,
                boxID: boxed ? String(repeating: "ab", count: 16) : nil, boxAgent: boxed ? "codex" : nil, source: source)
        }
        #expect(try options("/private/copy").get().source == "/private/copy")
        #expect(try options(nil).get().source == nil)
        #expect(options("copy") == .failure(.box("--source must be an absolute path: copy")))
        #expect(options("/copy\0/etc") == .failure(.containsNUL))
        #expect(options("/private/copy", boxed: false) == .failure(.box("--source is for boxed agent runs (--box-id)")))
    }

    @Test("a sign-in link split over two reads opens its port once")
    func signInLinkOverTwoReads() {
        let session = BoxSession(id: 1, terminal: true, command: ["/usr/local/bin/claude"])
        let opened = Mutex<[Int]>([])
        session.onSignInLink { port in opened.withLock { $0.append(port) } }
        session.emit(Data("open https://example.com/?redirect_uri=http%3A%2F%2Flocal".utf8), stderr: false)
        #expect(opened.withLock { $0 } == [])
        session.emit(Data("host%3A46395%2Fcallback \n".utf8), stderr: false)
        session.emit(Data("waiting for the browser\n".utf8), stderr: false)
        #expect(opened.withLock { $0 } == [46395])
    }
    @Test("a note that comes while the agent runs waits for its end")
    func lateNotesWait() async throws {
        var ends: [Int32] = [-1, -1]
        #if canImport(Darwin)
        let type = SOCK_STREAM
        #else
        let type = Int32(SOCK_STREAM.rawValue)
        #endif
        try #require(socketpair(AF_UNIX, type, 0, &ends) == 0)
        let client = BoxClientSession(fd: ends[0], terminal: false, handshake: nil)
        func frame(_ line: String) -> BoxAttachFrame { .note(Array(line.utf8)) }
        for sent in [frame("box port 5173 is open"), .started, frame("the box's edits stay in the box"), .exit(3)] {
            #expect(writeAll(ends[1], sent.encoded))
        }
        #expect(await client.run() == 3)
        #expect(client.lateNotes == ["the box's edits stay in the box"])
        close(ends[1])
    }

    @Test("a box port's line reaches a run only until its agent runs")
    func portNotesStopAtTheStart() async throws {
        var ends: [Int32] = [-1, -1]
        #if canImport(Darwin)
        let type = SOCK_STREAM
        #else
        let type = Int32(SOCK_STREAM.rawValue)
        #endif
        try #require(socketpair(AF_UNIX, type, 0, &ends) == 0)
        let session = BoxSession(id: 1, terminal: false, command: ["/usr/local/bin/claude"])
        let connection = BoxConnection(fd: ends[1])
        session.attach(connection)
        session.noteWhileStarting("early")
        let host = try FakeHost()
        let machine = try FakeMachine(options: host.options, request: host.request("claude"))
        await session.started(FakeProcess(BoxGuestCommand(name: "rv-claude-1", arguments: []), machine: machine))
        session.noteWhileStarting("a port")
        session.note("work left behind")
        machine.ports.stop()
        connection.shutdown()
        var decoder = BoxAttachFrame.Decoder()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while case let count = readSome(ends[0], &buffer), count > 0 { decoder.feed(Array(buffer[0..<count])) }
        var lines: [String] = []
        while case .success(let frame?) = decoder.next() {
            if case .note(let line) = frame { lines.append(String(decoding: line, as: UTF8.self)) }
        }
        #expect(lines == ["early", "work left behind"])
        close(ends[0])
    }
}
