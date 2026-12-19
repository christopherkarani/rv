import Darwin
import Foundation
import RVMicroVMCore
import Synchronization

/// Host half of the loopback relays: one unix listener per relayed port,
/// each accepted connection bridged to host `127.0.0.1:<port>`.
/// Containerization connects to these sockets for every guest connection.
final class HostRelay: Sendable {
    private let listeners: [Int32]
    private let paths: [String]
    private let stopped = Atomic<Bool>(false)
    private let listenerStop = ListenerStop()
    private let budget = BridgeBudget()
    /// Bytes on these relays count as the box being busy (``BoxActivity``).
    private let activity: BoxActivity?
    /// The ports whose relay carries connections. A port no live session
    /// relays is shut (``BoxWarmHolder/openRelayPorts``): it may have
    /// changed hands since the run that brought it left.
    private let openPorts: Mutex<Set<Int>>

    private init(listeners: [Int32], paths: [String], ports: [Int], activity: BoxActivity?) {
        self.listeners = listeners
        self.paths = paths
        self.activity = activity
        self.openPorts = Mutex(Set(ports))
    }

    /// Binds every listener before returning. On failure nothing is left bound.
    static func start(_ plan: RelayPlan, activity: BoxActivity? = nil) -> Result<HostRelay, RelayError> {
        var listeners: [Int32] = []
        var paths: [String] = []
        for entry in plan.entries {
            switch bindListener(path: entry.hostSocket) {
            case .failure(let error):
                listeners.forEach { close($0) }
                paths.forEach { unlink($0) }
                return .failure(error)
            case .success(let fd):
                listeners.append(fd)
                paths.append(entry.hostSocket)
            }
        }
        let relay = HostRelay(listeners: listeners, paths: paths, ports: plan.entries.map(\.port), activity: activity)
        for (fd, entry) in zip(listeners, plan.entries) {
            let port = entry.port
            Thread.detachNewThread { [relay] in relay.acceptLoop(listener: fd, port: port) }
        }
        return .success(relay)
    }

    func stop() {
        guard stopped.exchange(true, ordering: .acquiringAndReleasing) == false else { return }
        listenerStop.fire()
        paths.forEach { unlink($0) }
    }

    /// Opens the relays of `ports` and shuts every other one.
    func setOpen(ports: Set<Int>) { openPorts.withLock { $0 = ports } }

    private func acceptLoop(listener: Int32, port: Int) {
        defer { close(listener) }
        while stopped.load(ordering: .acquiring) == false, listenerStop.waitForConnection(listener) {
            let client = accept(listener, nil, nil)
            if client < 0 { continue }
            SocketBridge.suppressSigpipe(client)
            // Over budget, or shut (no live session relays this port): the
            // guest sees a reset.
            guard openPorts.withLock({ $0.contains(port) }), budget.tryAcquire() else {
                close(client)
                continue
            }
            Thread.detachNewThread { [budget, activity] in
                Self.bridge(client: client, port: port, activity: activity)
                budget.release()
            }
        }
    }

    private static func bridge(client: Int32, port: Int, activity: BoxActivity?) {
        guard let upstream = connectLoopback(port: port) else {
            close(client)
            return
        }
        SocketBridge.bridge(client: client, upstream: upstream, activity: activity)
    }

    static func bindListener(path: String) -> Result<Int32, RelayError> {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(.socket(errno)) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else {
            close(fd)
            return .failure(.pathTooLong(path))
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: path.utf8)
            raw[path.utf8.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 64) == 0 else {
            let code = errno
            close(fd)
            unlink(path)
            return .failure(.bind(path, code))
        }
        return .success(fd)
    }
}

/// gh in the box (``BoxGitHubRelay``): the Mac end of the guest's
/// `/run/rv/gh.sock`. Each connection's request head is read and checked
/// (api.github.com only), the gateway's `/s/<secret>` route is put in front
/// of its path, and the request goes to rv's gateway on `gatewayPort`; the
/// rest is copied both ways. A head that does not arrive, or that the
/// rewrite refuses, never reaches the gateway.
final class GitHubAPIRelay: Sendable {
    private let listener: Int32
    private let path: String
    let gatewayPort: Int
    private let stopped = Atomic<Bool>(false)
    private let listenerStop = ListenerStop()
    private let budget = BridgeBudget(limit: 32)
    private let open = Atomic<Bool>(true)

    /// How long a client may take to send its request head.
    static let headTimeoutMilliseconds: Int32 = 10_000

    private init(listener: Int32, path: String, gatewayPort: Int) {
        self.listener = listener
        self.path = path
        self.gatewayPort = gatewayPort
    }

    static func start(hostSocket: String, gatewayPort: Int) -> Result<GitHubAPIRelay, RelayError> {
        switch HostRelay.bindListener(path: hostSocket) {
        case .failure(let error):
            return .failure(error)
        case .success(let fd):
            let relay = GitHubAPIRelay(listener: fd, path: hostSocket, gatewayPort: gatewayPort)
            Thread.detachNewThread { [relay] in relay.acceptLoop() }
            return .success(relay)
        }
    }

    func stop() {
        guard stopped.exchange(true, ordering: .acquiringAndReleasing) == false else { return }
        listenerStop.fire()
        unlink(path)
    }

    func setOpen(_ value: Bool) { open.store(value, ordering: .releasing) }

    private func acceptLoop() {
        defer { close(listener) }
        while stopped.load(ordering: .acquiring) == false, listenerStop.waitForConnection(listener) {
            let client = accept(listener, nil, nil)
            if client < 0 { continue }
            SocketBridge.suppressSigpipe(client)
            guard open.load(ordering: .acquiring), budget.tryAcquire() else {
                close(client)
                continue
            }
            let port = gatewayPort
            Thread.detachNewThread { [budget] in
                Self.serve(client: client, gatewayPort: port)
                budget.release()
            }
        }
    }

    private static func serve(client: Int32, gatewayPort: Int) {
        var buffered: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            switch BoxGitHubRelay.rewrite(buffered) {
            case .incomplete:
                var descriptor = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
                let count: Int
                if poll(&descriptor, 1, headTimeoutMilliseconds) > 0 {
                    count = chunk.withUnsafeMutableBytes { read(client, $0.baseAddress, $0.count) }
                } else {
                    count = 0
                }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else {
                    close(client)
                    return
                }
                buffered += chunk[..<count]
            case .refuse(let answer):
                _ = writeAll(client, answer)
                close(client)
                return
            case .forward(let head):
                guard let upstream = connectLoopback(port: gatewayPort) else {
                    _ = writeAll(client, BoxGitHubRelay.response(502, "Bad Gateway", "rv: the gateway is not running"))
                    close(client)
                    return
                }
                SocketBridge.suppressSigpipe(upstream)
                guard writeAll(upstream, head) else {
                    close(upstream)
                    close(client)
                    return
                }
                SocketBridge.bridge(client: client, upstream: upstream)
                return
            }
        }
    }
}

enum RelayError: Error, CustomStringConvertible {
    case socket(Int32)
    case pathTooLong(String)
    case bind(String, Int32)

    var description: String {
        switch self {
        case .socket(let code): "cannot create relay socket: \(String(cString: strerror(code)))"
        case .pathTooLong(let path): "relay socket path is too long: \(path)"
        case .bind(let path, let code): "cannot listen on \(path): \(String(cString: strerror(code)))"
        }
    }
}

/// Mac-to-box ports (plan 1.9): the Mac's 127.0.0.1:<port> is bridged to a
/// host unix socket Containerization relays out of the guest (`.outOf`),
/// where the guest relay's `pub:` pair connects to guest 127.0.0.1:<port>.
/// Loopback only: nothing off the Mac reaches the box.
final class PublishRelay: Sendable {
    private let listeners: [Int32]
    private let stopped = Atomic<Bool>(false)
    private let listenerStop = ListenerStop()
    private let budget = BridgeBudget()
    /// A connection from the Mac wakes a resting box (``BoxActivity``).
    private let activity: BoxActivity?

    private init(listeners: [Int32], activity: BoxActivity?) {
        self.listeners = listeners
        self.activity = activity
    }

    /// `ports` pairs each Mac port with its host unix socket. A port the
    /// Mac already uses is skipped and named in `busy`, never fatal: the
    /// box still starts and the agent's server is reachable from inside.
    static func start(
        _ ports: [(port: Int, hostSocket: String)], activity: BoxActivity? = nil
    ) -> (relay: PublishRelay, busy: [Int]) {
        var listeners: [Int32] = []
        var bound: [(Int32, String)] = []
        var busy: [Int] = []
        for entry in ports {
            guard let fd = bindLoopback(port: entry.port) else {
                busy.append(entry.port)
                continue
            }
            listeners.append(fd)
            bound.append((fd, entry.hostSocket))
        }
        let relay = PublishRelay(listeners: listeners, activity: activity)
        for (fd, socket) in bound {
            Thread.detachNewThread { [relay] in relay.acceptLoop(listener: fd, hostSocket: socket) }
        }
        return (relay, busy)
    }

    func stop() {
        guard stopped.exchange(true, ordering: .acquiringAndReleasing) == false else { return }
        listenerStop.fire()
    }

    private func acceptLoop(listener: Int32, hostSocket: String) {
        defer { close(listener) }
        while stopped.load(ordering: .acquiring) == false, listenerStop.waitForConnection(listener) {
            let client = accept(listener, nil, nil)
            if client < 0 { continue }
            SocketBridge.suppressSigpipe(client)
            // Wakes a resting box before the bridge reaches into it.
            activity?.touch()
            guard budget.tryAcquire() else {
                close(client)
                continue
            }
            Thread.detachNewThread { [budget, activity] in
                if let upstream = connectUnix(path: hostSocket) {
                    SocketBridge.bridge(client: client, upstream: upstream, activity: activity)
                } else {
                    close(client)
                }
                budget.release()
            }
        }
    }

    /// 127.0.0.1:<port>, nil when the Mac already uses it. Shared with
    /// ``BoxPortForwarder``. A port a Mac program serves on the wildcard
    /// address counts as used: SO_REUSEADDR would let this bind succeed
    /// over it and quietly take its loopback connections, so it is probed
    /// first.
    static func bindLoopback(port: Int) -> Int32? {
        guard isServedOnLoopback(port: port) == false else { return nil }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr = in_addr(s_addr: UInt32(0x7f00_0001).bigEndian)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 64) == 0 else {
            close(fd)
            return nil
        }
        return fd
    }
}

extension PublishRelay {
    /// Whether a program answers on 127.0.0.1:<port> (the wildcard address
    /// included). Fails closed: no answer within 200 ms, or an error other
    /// than a refusal, counts as served.
    static func isServedOnLoopback(port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return true }
        defer { Darwin.close(fd) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        SocketBridge.suppressSigpipe(fd)
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return true }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr = in_addr(s_addr: UInt32(0x7f00_0001).bigEndian)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connected == 0 { return true }
        if errno == ECONNREFUSED { return false }
        guard errno == EINPROGRESS else { return true }
        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&descriptor, 1, 200) > 0 else { return true }
        var failure: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &length) == 0 else { return true }
        return failure != ECONNREFUSED
    }
}

/// Connects to a host unix socket, nil when nobody listens.
func connectUnix(path: String) -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let capacity = MemoryLayout.size(ofValue: address.sun_path)
    guard path.utf8.count < capacity else {
        close(fd)
        return nil
    }
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
        raw.copyBytes(from: path.utf8)
        raw[path.utf8.count] = 0
    }
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else {
        close(fd)
        return nil
    }
    return fd
}
