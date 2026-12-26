#if canImport(Darwin)
import Darwin
import Foundation
import RVIPC
import Synchronization

enum DarwinFrameError: Error, Sendable, Equatable {
    case socket
    case bind
    case listen
    case connect
    case eof
    case pathTooLong
    case alreadyStarted
}

/// Darwin AF_UNIX frames. Same algebra as Linux `UnixFrameIO`: pathname
/// sockets only, `FD_CLOEXEC`, `SO_NOSIGPIPE`, `EINTR`-retrying exact reads.
enum DarwinFrameIO {
    static func openStream() throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DarwinFrameError.socket }
        guard Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC) >= 0 else {
            Darwin.close(fd)
            throw DarwinFrameError.socket
        }
        ignorePipe(fd)
        return fd
    }

    static func writeFrame(fd: Int32, body: Data) throws {
        try sendAll(fd: fd, data: try ServiceFrames.encode(body: body))
    }

    static func readFrame(fd: Int32) throws -> Data {
        let header = try recvExact(fd: fd, count: 4)
        let length = try FrameCodec.bodyCount(fromHeader: header)
        let body = try recvExact(fd: fd, count: length)
        return try FrameCodec.decode(header: header, body: body)
    }

    static func recvExact(fd: Int32, count: Int) throws -> Data {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            // unsafe: `base + offset` stays inside the buffer because the loop runs only while offset <
            // count, and the closure's buffer outlives the syscall.
            let n = unsafe data.withUnsafeMutableBytes { buf -> Int in
                guard let base = buf.baseAddress else { return -1 }
                return unsafe Darwin.recv(fd, base + offset, count - offset, 0)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw DarwinFrameError.eof
            }
            if n == 0 { throw DarwinFrameError.eof }
            offset += n
        }
        return data
    }

    /// Every send's flags. Per send, not only `SO_NOSIGPIPE`, which Darwin
    /// refuses to set on a socket whose peer is already gone. Here an
    /// accepted socket inherits the option from the listening socket, and
    /// one whose peer is gone when it is accepted has its receive timeout
    /// refused too and is closed unanswered; the flag keeps a reply from
    /// raising SIGPIPE if either stops being so.
    static let sendFlags = Int32(MSG_NOSIGNAL)

    static func sendAll(fd: Int32, data: Data) throws {
        var offset = 0
        // unsafe: `base + offset` stays inside the buffer because the loop runs only while offset < count,
        // and the closure's buffer outlives the syscall.
        unsafe try data.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { throw DarwinFrameError.eof }
            while offset < data.count {
                let n = unsafe Darwin.send(fd, base + offset, data.count - offset, sendFlags)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw DarwinFrameError.eof
                }
                if n == 0 { throw DarwinFrameError.eof }
                offset += n
            }
        }
    }

    static func sockaddr(path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPath = MemoryLayout.size(ofValue: addr.sun_path)
        guard path.utf8.count + 1 <= maxPath else {
            throw DarwinFrameError.pathTooLong
        }
        path.withCString { cString in
            withUnsafeMutablePointer(to: &addr.sun_path) { sunPath in
                // unsafe: the guard above ensures path bytes + NUL fit in sun_path, and strncpy copies at
                // most maxPath - 1 bytes into the zeroed sun_path, so it stays in bounds and NUL-terminated.
                let dest = unsafe UnsafeMutableRawPointer(sunPath).assumingMemoryBound(to: CChar.self)
                _ = unsafe Darwin.strncpy(dest, cString, maxPath - 1)
            }
        }
        return addr
    }

    /// Same-UID peer check. Anything else is dropped before any byte is read.
    static func peerUID(fd: Int32) -> uid_t? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        // unsafe: `&` passes pointers to locals (`gid`, `uid`) that outlive the call.
        guard unsafe Darwin.getpeereid(fd, &uid, &gid) == 0 else { return nil }
        return uid
    }

    static func ignorePipe(_ fd: Int32) {
        var one: Int32 = 1
        // unsafe: `&` passes pointers to locals (`one`) that outlive the call.
        _ = unsafe Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }
}

/// AF_UNIX listener for macOS `rvd`. Serves `sdk/WIRE.md` over the socket from
/// `UnixSocketPath.production()` through the same `ServiceRuntime` seam as XPC.
public final class UnixSocketListener: Sendable {
    private let runtime: ServiceRuntime
    private let watchdog: IdleWatchdog
    public let socketURL: URL
    private let limits: UnixConnectionLimits
    private let slots: UnixConnectionSlots
    /// Test seam: runs on the accept queue after `accept`, before the
    /// socket options are set.
    private let afterAccept: @Sendable () -> Void
    private let state = Mutex<ListenerState>(ListenerState())
    /// A caller of this socket is waiting on the reply (a hook holds its
    /// agent's tool call), so accept, the serve loop and the handler task
    /// all run at user-initiated QoS, like the judge offload they hand to.
    /// At the default QoS they queue behind every other default-QoS task
    /// in the process: with one busy task per core, each yielding every
    /// 20 ms, a `Hello` waited 11 s on a 14-core Mac (1-2 ms at
    /// user-initiated), and missed its 5 s window on a 3-core CI runner.
    static let serveQoS: DispatchQoS = .userInitiated
    static let servePriority: TaskPriority = .userInitiated
    private let queue = DispatchQueue(label: "rv.unix-socket", qos: UnixSocketListener.serveQoS)
    /// Connections serve here, never on `queue`: each `serve` loop blocks in
    /// `recv` for the life of its connection, so serving on the serial accept
    /// queue would starve every later accept behind the first connection.
    private let connections = DispatchQueue(
        label: "rv.unix-socket-connections",
        qos: UnixSocketListener.serveQoS,
        attributes: .concurrent
    )

    private struct ListenerState {
        var listenFD: Int32 = -1
        var source: ReadSource?
        /// True once `start` bound and is listening. `stop` unlinks the
        /// socket file only then: a never-started listener must not remove a
        /// path it does not own.
        var ownsSocket: Bool = false
        /// True once `startAccepting` resumed the accept source.
        var accepting: Bool = false
    }

    /// Dispatch sources are thread-safe handles. Only the listener touches
    /// the source, and only under `state`, so sharing it there is sound.
    private struct ReadSource: @unchecked Sendable {
        let source: DispatchSourceRead
    }

    public convenience init(
        runtime: ServiceRuntime,
        watchdog: IdleWatchdog,
        socketURL: URL,
        limits: UnixConnectionLimits = .standard
    ) {
        self.init(runtime: runtime, watchdog: watchdog, socketURL: socketURL, limits: limits, afterAccept: {})
    }

    init(
        runtime: ServiceRuntime,
        watchdog: IdleWatchdog,
        socketURL: URL,
        limits: UnixConnectionLimits,
        afterAccept: @escaping @Sendable () -> Void
    ) {
        self.runtime = runtime
        self.watchdog = watchdog
        self.socketURL = socketURL
        self.limits = limits
        self.slots = UnixConnectionSlots(limit: limits.maxConnections)
        self.afterAccept = afterAccept
    }

    /// `bind` then `startAccepting`.
    public func start() throws {
        try bind()
        startAccepting()
    }

    /// Binds and listens without accepting. rvd does this before its
    /// startup backoff wait: a client meanwhile connects into the backlog
    /// and waits for a reply, which hooks read as a slow rvd (TIMEOUT,
    /// ask/deny), never as an absent one (ENOENT/ECONNREFUSED, the only
    /// failure observe mode steps aside for).
    public func bind() throws {
        let already = state.withLock { $0.source != nil }
        guard already == false else { throw DarwinFrameError.alreadyStarted }
        try UnixSocketPath.prepareRuntime(for: socketURL)
        let fd = try DarwinFrameIO.openStream()
        var addr = try DarwinFrameIO.sockaddr(path: socketURL.path)
        let bindOK = withUnsafePointer(to: &addr) { ptr in
            // unsafe: sockaddr_un is layout-compatible with sockaddr for bind(2); the rebound pointer is used
            // only inside the closure with the true struct size.
            unsafe ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                unsafe Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindOK == 0 else {
            Darwin.close(fd)
            throw DarwinFrameError.bind
        }
        do {
            try UnixSocketPath.applyOwnerOnlySocketMode(to: socketURL)
        } catch {
            Darwin.close(fd)
            throw error
        }
        guard Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            throw DarwinFrameError.listen
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptOne()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        state.withLock {
            $0.listenFD = fd
            $0.source = ReadSource(source: source)
            $0.ownsSocket = true
        }
    }

    /// Starts serving the connections `bind` queued and every later one.
    /// No-op before `bind` or after the first call.
    public func startAccepting() {
        let source = state.withLock { state -> ReadSource? in
            guard state.accepting == false, let source = state.source else { return nil }
            state.accepting = true
            return source
        }
        source?.source.resume()
    }

    /// Accepts and closes every connection that queued while bound but not
    /// accepting (rvd's backoff wait). Those hooks have likely given up;
    /// one still waiting reads EOF or a reset, which hooks treat as a
    /// connection failure (ask/deny), never as an absent rvd. A request
    /// nobody waits for is never evaluated. No-op once accepting. Bounded,
    /// so a stream of new clients cannot hold rvd here.
    public func dropQueued() {
        let fd = state.withLock { $0.accepting ? -1 : $0.listenFD }
        guard fd >= 0 else { return }
        let flags = Darwin.fcntl(fd, F_GETFL)
        guard flags >= 0, Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return }
        defer { _ = Darwin.fcntl(fd, F_SETFL, flags) }
        var dropped = 0
        while dropped < 64 {
            let client = Darwin.accept(fd, nil, nil)
            if client >= 0 {
                Darwin.close(client)
                dropped += 1
            } else if errno != EINTR {
                return
            }
        }
    }

    public func stop() {
        let held = state.withLock { state -> (ReadSource?, Bool, Bool) in
            let current = state.source
            let owned = state.ownsSocket
            let accepting = state.accepting
            state.source = nil
            state.listenFD = -1
            state.ownsSocket = false
            state.accepting = false
            return (current, owned, accepting)
        }
        held.0?.source.cancel()
        // A source created by `bind` stays suspended until `startAccepting`;
        // resuming it after cancel runs the cancel handler (which closes the
        // descriptor) and never delivers an accept.
        if held.2 == false { held.0?.source.resume() }
        guard held.1 else { return }
        UnixSocketPath.removeSocketFileIfSocket(at: socketURL)
    }

    private func acceptOne() {
        let listenFD = state.withLock { $0.listenFD }
        let client = Darwin.accept(listenFD, nil, nil)
        guard client >= 0 else { return }
        afterAccept()
        guard DarwinFrameIO.peerUID(fd: client) == Darwin.getuid() else {
            Darwin.close(client)
            return
        }
        DarwinFrameIO.ignorePipe(client)
        guard limits.applyTimeouts(to: client), slots.acquire() else {
            Darwin.close(client)
            return
        }
        connections.async {
            defer { self.slots.release() }
            self.serve(client)
        }
    }

    private func serve(_ fd: Int32) {
        var handshakeOK = false
        defer { Darwin.close(fd) }
        while true {
            guard let body = try? DarwinFrameIO.readFrame(fd: fd) else { return }
            let receivedAt = ContinuousClock.now
            // Refused once rvd decided to exit: closing the connection sends
            // the client to the relaunched daemon.
            guard watchdog.beginRequest() else { return }
            let runtime = self.runtime
            let incoming: IncomingReply
            // Hello on this thread: never behind the actor or queued evaluations.
            if let hello = runtime.helloReply(body) {
                incoming = hello
            } else {
                let gate = DarwinReplyGate()
                let accepted = handshakeOK
                // On the request's own lane, off the cooperative pool: a
                // caller blocked on this reply cannot pin the pool that has
                // to run the actor, and a busy pool cannot hold the reply
                // past the hook's deadline (`HookLane`).
                Task(executorPreference: HookLane("rv.serve"), priority: Self.servePriority) {
                    // acceptOne already dropped every peer whose uid is not ours.
                    let incoming = await runtime.handleIncoming(
                        body, handshakeOK: accepted, sameUIDSocket: true, receivedAt: receivedAt)
                    gate.finish(incoming)
                }
                incoming = gate.wait()
            }
            handshakeOK = incoming.handshakeAccepted
            // A reply the peer did not take within the send timeout leaves
            // the stream mid-frame: close the connection, freeing its slot.
            let sent = (try? DarwinFrameIO.writeFrame(fd: fd, body: incoming.frame)) != nil
            watchdog.endRequest()
            guard sent else { return }
        }
    }
}

final class DarwinEvaluateClient {
    let path: String
    private var fd: Int32 = -1

    init(path: String) {
        self.path = path
    }

    func connect() throws {
        let sock = try DarwinFrameIO.openStream()
        var addr = try DarwinFrameIO.sockaddr(path: path)
        let ok = withUnsafePointer(to: &addr) { ptr in
            // unsafe: sockaddr_un is layout-compatible with sockaddr for connect(2); the rebound pointer is
            // used only inside the closure with the true struct size.
            unsafe ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                unsafe Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard ok == 0 else {
            Darwin.close(sock)
            throw DarwinFrameError.connect
        }
        fd = sock
    }

    func send(body: Data) throws -> Data {
        try DarwinFrameIO.writeFrame(fd: fd, body: body)
        return try DarwinFrameIO.readFrame(fd: fd)
    }

    func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }
}

final class DarwinReplyGate: Sendable {
    private let sem = DispatchSemaphore(value: 0)
    private let box = Mutex<IncomingReply?>(nil)

    func finish(_ reply: IncomingReply) {
        box.withLock { $0 = reply }
        sem.signal()
    }

    func wait() -> IncomingReply {
        sem.wait()
        return box.withLock { $0 } ?? IncomingReply(frame: Data(), handshakeAccepted: false)
    }
}

func retryDarwinConnect(path: String, attempts: Int = 40) throws -> DarwinEvaluateClient {
    var last: Error = DarwinFrameError.connect
    for _ in 0..<attempts {
        let client = DarwinEvaluateClient(path: path)
        do {
            try client.connect()
            return client
        } catch {
            last = error
            Darwin.usleep(50_000)
        }
    }
    throw last
}
#endif
