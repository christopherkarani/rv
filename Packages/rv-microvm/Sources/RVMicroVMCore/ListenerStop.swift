#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Synchronization

/// Lets an accept loop sleep until a connection or its stop, with no
/// timer (19 Dec 2026: each loop woke every 250 ms to check a flag, about
/// 60 wakeups a second per box). `fire` writes one byte to a pipe every
/// waiter polls beside its listener; the byte is never read, so every
/// waiter, now or later, sees it.
public final class ListenerStop: Sendable {
    private let readEnd: Int32
    private let writeEnd: Int32
    private let fired = Atomic<Bool>(false)

    public init() {
        var ends: [Int32] = [-1, -1]
        if pipe(&ends) == 0 {
            for fd in ends { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
            _ = fcntl(ends[1], F_SETFL, fcntl(ends[1], F_GETFL) | O_NONBLOCK)
        }
        readEnd = ends[0]
        writeEnd = ends[1]
    }

    deinit {
        if readEnd >= 0 { close(readEnd) }
        if writeEnd >= 0 { close(writeEnd) }
    }

    public var isFired: Bool { fired.load(ordering: .acquiring) }

    public func fire() {
        guard fired.exchange(true, ordering: .acquiringAndReleasing) == false, writeEnd >= 0 else { return }
        var byte: UInt8 = 1
        _ = write(writeEnd, &byte, 1)
    }

    /// True when `listener` has a connection to accept; false once the
    /// stop fired or the listener failed. Without a pipe (none could be
    /// made) it falls back to a 250 ms poll, as before.
    public func waitForConnection(_ listener: Int32) -> Bool {
        while true {
            if isFired { return false }
            var descriptors = [
                pollfd(fd: listener, events: Int16(POLLIN), revents: 0),
                pollfd(fd: readEnd, events: Int16(POLLIN), revents: 0),
            ]
            let ready = poll(&descriptors, readEnd >= 0 ? 2 : 1, readEnd >= 0 ? -1 : 250)
            if ready < 0 {
                if errno == EINTR { continue }
                return false
            }
            if ready == 0 { continue }
            if readEnd >= 0, descriptors[1].revents != 0 { return false }
            let revents = descriptors[0].revents
            if revents & Int16(POLLIN) != 0 { return true }
            if revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 { return false }
        }
    }
}
