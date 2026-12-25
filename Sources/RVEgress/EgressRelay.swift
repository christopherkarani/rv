#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation
import Synchronization

/// The two byte streams of one admitted connection. Each direction copies on
/// a thread of its own, so a slow reader on one side, or an upload held for
/// the user's answer, never stops the other direction or another connection.
/// The caller owns both sockets and closes them after `run`.
struct EgressRelay: ~Copyable {
    /// Neither side speaks for this long: the connection is closed.
    private static let idleLimit: TimeInterval = 3600

    let client: Int32
    let upstream: Int32
    /// Sees each chunk headed upstream before it is written; false ends that direction.
    let admitOutbound: (@Sendable (Int) -> Bool)?
    /// Read at least once a second; false ends both directions.
    let isServing: @Sendable () -> Bool
    let startThread: EgressThread.Starter

    /// Blocks until both directions have ended. Carries nothing when the
    /// second direction gets no thread: the caller closes both sockets.
    consuming func run() {
        let activity = EgressRelayActivity()
        let inbound = Direction(source: upstream, destination: client, admit: nil, activity: activity, isServing: isServing)
        let outbound = Direction(
            source: client, destination: upstream, admit: admitOutbound, activity: activity, isServing: isServing)
        let inboundEnded = DispatchSemaphore(value: 0)
        // Darwin's `send` blocks despite MSG_DONTWAIT unless the socket itself does not.
        for socket in [client, upstream] { _ = fcntl(socket, F_SETFL, fcntl(socket, F_GETFL) | O_NONBLOCK) }
        let started = startThread {
            inbound.copy()
            inboundEnded.signal()
        }
        guard started else { return }
        outbound.copy()
        inboundEnded.wait()
    }

    private struct Direction: Sendable {
        let source: Int32
        let destination: Int32
        let admit: (@Sendable (Int) -> Bool)?
        let activity: EgressRelayActivity
        let isServing: @Sendable () -> Bool

        func copy() {
            var sourceFailed = false
            var buffer = [UInt8](repeating: 0, count: 32_768)
            // POLLERR and POLLHUP are not read here: bytes that arrived
            // before them are still to be delivered, and `recv` reports the
            // end or the error once they are.
            while waitUntilReady(source, for: Int16(POLLIN)) {
                let count = recv(source, &buffer, buffer.count, Int32(MSG_DONTWAIT))
                if count < 0, errno == EINTR || errno == EAGAIN { continue }
                sourceFailed = count < 0
                guard count > 0, admit?(count) ?? true, deliver(buffer, count: count) else { break }
            }
            shutdown(source, Int32(SHUT_RD))
            // An end of stream is passed on and the other direction goes on.
            // A failed source can take no more bytes either, so both end.
            shutdown(destination, Int32(sourceFailed ? SHUT_RDWR : SHUT_WR))
        }

        /// Writes the first `count` bytes, never blocking in `send`: a peer that stopped
        /// reading must not hold this thread once the proxy has stopped.
        private func deliver(_ bytes: [UInt8], count: Int) -> Bool {
            let flags = Int32(MSG_NOSIGNAL) | Int32(MSG_DONTWAIT)
            var offset = 0
            while offset < count {
                let sent = bytes.withUnsafeBytes {
                    send(destination, $0.baseAddress?.advanced(by: offset), count - offset, flags)
                }
                if sent > 0 {
                    offset += sent
                } else if sent < 0, errno == EINTR {
                    continue
                } else {
                    guard sent < 0, errno == EAGAIN, waitUntilReady(destination, for: Int16(POLLOUT)) else { return false }
                }
            }
            return true
        }

        /// False when the proxy stopped, the connection sat idle past the limit, or `poll` failed.
        private func waitUntilReady(_ descriptor: Int32, for events: Int16) -> Bool {
            while isServing() {
                var item = pollfd(fd: descriptor, events: events, revents: 0)
                let ready = poll(&item, 1, 1000)
                if ready > 0 {
                    activity.note()
                    return true
                }
                if ready < 0, errno != EINTR { return false }
                if ready == 0, activity.idle >= EgressRelay.idleLimit { return false }
            }
            return false
        }
    }
}

/// When either direction of one relay last moved.
private final class EgressRelayActivity: Sendable {
    private let last = Mutex(Date())

    func note() {
        last.withLock { $0 = Date() }
    }

    var idle: TimeInterval {
        last.withLock { Date().timeIntervalSince($0) }
    }
}
