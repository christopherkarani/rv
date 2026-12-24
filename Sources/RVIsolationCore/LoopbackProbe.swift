#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Whether a program already answers on 127.0.0.1:`port`, one serving on
/// the wildcard address included. On macOS a loopback bind with
/// SO_REUSEADDR succeeds over such a program and quietly takes its
/// loopback connections, so rv probes a port it merely prefers before it
/// binds there. Fails closed: a probe that cannot tell (no socket, no
/// answer within `timeoutMilliseconds`, an error other than a refusal)
/// counts as served.
package enum LoopbackProbe {
    /// Unprivileged and not the ephemeral wildcard: a recorded 0 or a low
    /// port is never asked for.
    package static func isUsable(_ port: Int) -> Bool { (1024...65_535).contains(port) }

    /// `port` when a listener may ask for it: usable, and no program answers
    /// there already.
    package static func free(_ port: Int?) -> Int? {
        guard let port, isUsable(port), isServed(port: port) == false else { return nil }
        return port
    }

    package static func isServed(port: Int, timeoutMilliseconds: Int32 = 200) -> Bool {
        guard (1...65_535).contains(port) else { return true }
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { return true }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return true }
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connected == 0 { return true }
        if errno == ECONNREFUSED { return false }
        guard errno == EINPROGRESS else { return true }
        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&descriptor, 1, timeoutMilliseconds) > 0 else { return true }
        var failure: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &length) == 0 else { return true }
        return failure != ECONNREFUSED
    }
}
