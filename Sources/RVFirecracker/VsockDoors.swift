import Dispatch
import Foundation
import Glibc
import RVBoxHost
import RVMicroVMCore
import Synchronization

/// Joins unix sockets of the host to vsock ports of one box, as
/// Containerization does for a box on a Mac: rv's relays, which decide what
/// a connection may reach, only ever see a unix socket.
///
/// A guest that connects to a port nobody opened here is refused by
/// Firecracker, for want of a socket named after it.
final class VsockDoors: Sendable {
    /// One vsock port and the host's unix socket that belongs to it.
    struct Door: Equatable, Sendable {
        var port: UInt32
        var socket: String
    }

    /// A vsock port that rv itself answers, one connection at a time.
    struct Service: Sendable {
        var port: UInt32
        /// Takes over the guest's connection and closes it.
        var serve: @Sendable (Int32) -> Void
    }

    private struct Listener {
        var descriptor: Int32
        var path: String
        var budget: BridgeBudget
        /// Takes over an accepted connection and closes it.
        var serve: @Sendable (Int32) -> Void
    }

    /// The sockets it listens on.
    let paths: [String]
    private let listenerStop = ListenerStop()

    private init(paths: [String]) { self.paths = paths }

    /// `into` the host: the guest connects to the port, and a relay listens
    /// on the socket. `outOf` the host: a relay connects to the socket, and
    /// the guest listens on the port. `services`: the guest connects to
    /// each. All sockets are bound when it returns, or none.
    static func open(
        _ channel: GuestChannel, into: [Door], outOf: [Door], services: [Service] = []
    ) throws(SetupError) -> VsockDoors {
        // What the guest keeps open never uses up the host's own share.
        let (fromGuest, fromHost) = (BridgeBudget(), BridgeBudget())
        var listeners: [Listener] = []
        @Sendable func relay(_ connection: Int32, _ join: (Int32) -> Bridge?) {
            if let bridge = join(connection) { bridge.run() } else { HostSocket.close(connection) }
        }
        func listen(
            _ path: String, _ budget: BridgeBudget, _ serve: @escaping @Sendable (Int32) -> Void
        ) throws(SetupError) {
            switch HostRelay.bindListener(path: path) {
            case .success(let descriptor):
                listeners.append(Listener(descriptor: descriptor, path: path, budget: budget, serve: serve))
            case .failure(let error):
                for listener in listeners {
                    HostSocket.close(listener.descriptor)
                    // unsafe: unlink gets the path as a C string that lives for the call.
                    _ = unsafe unlink(listener.path)
                }
                throw SetupError(error.description)
            }
        }
        for door in into {
            try listen(FirecrackerMachine.relaySocket(channel.socketPath, port: door.port), fromGuest) {
                relay($0) { guest in connectUnix(path: door.socket).map { Bridge(guest: guest, host: $0) } }
            }
        }
        for door in outOf {
            try listen(door.socket, fromHost) {
                relay($0) { host in
                    (try? channel.dial(door.port, writePatience: 0)).map { Bridge(guest: $0, host: host) }
                }
            }
        }
        for service in services {
            let path = FirecrackerMachine.relaySocket(channel.socketPath, port: service.port)
            try listen(path, BridgeBudget(limit: 1), service.serve)
        }
        let doors = VsockDoors(paths: listeners.map(\.path))
        for listener in listeners {
            Thread.detachNewThread { [doors] in doors.serve(listener) }
        }
        return doors
    }

    /// No new connections; the open ones end with their VM.
    func stop() {
        listenerStop.fire()
        for path in paths {
            // unsafe: unlink gets the path as a C string that lives for the call.
            _ = unsafe unlink(path)
        }
    }

    private func serve(_ listener: Listener) {
        defer { HostSocket.close(listener.descriptor) }
        while listenerStop.waitForConnection(listener.descriptor) {
            let connection = HostSocket.accept(listener.descriptor)
            guard connection >= 0 else {
                // Out of descriptors, most likely: some may close.
                usleep(10_000)
                continue
            }
            guard listener.budget.tryAcquire() else {
                HostSocket.close(connection)
                continue
            }
            Thread.detachNewThread {
                listener.serve(connection)
                listener.budget.release()
            }
        }
    }
}

/// One relayed connection: ``RelayFrames`` with the guest, plain bytes with
/// the host's relay.
private final class Bridge: Sendable {
    private struct State {
        /// The guest has all the host sent, and its end.
        var hostEnded = false
        /// The host's relay reads no more.
        var hostDeaf = false
    }

    private let guest: Int32
    private let host: Int32
    private let state = Mutex(State())

    init(guest: Int32, host: Int32) {
        self.guest = guest
        self.host = host
    }

    /// Copies both ways until both sides said their end or the connection
    /// broke, then closes both descriptors.
    func run() {
        let group = DispatchGroup()
        group.enter()
        Thread.detachNewThread { [self] in
            copyToGuest()
            group.leave()
        }
        copyToHost()
        group.wait()
        // The guest waits for this: a guest that closes first loses what
        // the host has not read (`rv_guest_relay.c`).
        HostSocket.close(guest)
        HostSocket.close(host)
    }

    private func breakOff() {
        HostSocket.shutDown(guest)
        HostSocket.shutDown(host)
    }

    private func copyToGuest() {
        var buffer = [UInt8](repeating: 0, count: RelayFrames.maximum)
        while true {
            let count = readSome(host, &buffer)
            if count < 0, errno == EINTR { continue }
            guard count >= 0, writeAll(guest, count == 0 ? RelayFrames.end : RelayFrames.frame(buffer[..<count]))
            else { return breakOff() }
            if count == 0 { break }
        }
        if state.withLock({ $0.hostEnded = true; return $0.hostDeaf }) { breakOff() }
    }

    private func copyToHost() {
        var reader = RelayFrames.Reader()
        var buffer = [UInt8](repeating: 0, count: 2 * RelayFrames.maximum)
        var deaf = false
        while reader.isOver == false {
            let count = readSome(guest, &buffer)
            if count < 0, errno == EINTR { continue }
            // No end was said: the guest's program, or its VM, is gone.
            guard count > 0 else { return breakOff() }
            var rest = buffer[..<count]
            do {
                while let bytes = try reader.next(&rest) {
                    if deaf || writeAll(host, Array(bytes)) { continue }
                    // It may still have an answer to give: drop what comes,
                    // and break off once the answer is through.
                    deaf = true
                    if state.withLock({ $0.hostDeaf = true; return $0.hostEnded }) { return breakOff() }
                }
            } catch {
                return breakOff()
            }
        }
        HostSocket.endSending(host)
    }
}
