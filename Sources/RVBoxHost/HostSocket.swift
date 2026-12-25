#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The socket calls the box host makes, where macOS and Linux spell them
/// differently (and under names a type here may also use for its own
/// methods: `close`, `shutdown`, `bind`).
package enum HostSocket {
    #if canImport(Darwin)
    private static let stream = SOCK_STREAM
    #else
    private static let stream = Int32(SOCK_STREAM.rawValue)
    #endif

    /// A close-on-exec stream socket, or a negative number (`errno` says why).
    package static func make(_ family: Int32) -> Int32 {
        let fd = socket(family, stream, 0)
        if fd >= 0 { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        return fd
    }

    /// Nil when `path` is too long for a unix socket.
    package static func unixAddress(_ path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: path.utf8)
            raw[path.utf8.count] = 0
        }
        #if canImport(Darwin)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        return address
    }

    static func loopbackAddress(port: Int) -> sockaddr_in {
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr = in_addr(s_addr: UInt32(0x7f00_0001).bigEndian)
        return address
    }

    package static func bind<Address>(_ fd: Int32, to address: Address) -> Bool {
        withSocketAddress(address) { pointer, length in systemBind(fd, pointer, length) } == 0
    }

    package static func connect<Address>(_ fd: Int32, to address: Address) -> Bool {
        withSocketAddress(address) { pointer, length in systemConnect(fd, pointer, length) } == 0
    }

    package static func listen(_ fd: Int32, backlog: Int32) -> Bool { systemListen(fd, backlog) == 0 }

    /// The next connection, close-on-exec, or a negative number.
    package static func accept(_ fd: Int32) -> Int32 {
        let connection = systemAccept(fd)
        if connection >= 0 { _ = fcntl(connection, F_SETFD, FD_CLOEXEC) }
        return connection
    }

    private static func withSocketAddress<Address>(
        _ address: Address, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32
    ) -> Int32 {
        withUnsafePointer(to: address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<Address>.size)) }
        }
    }

    /// Sends nothing more; the other end reads to its end.
    package static func endSending(_ fd: Int32) { _ = shutdown(fd, Int32(SHUT_WR)) }

    /// Ends both directions; the descriptor stays open.
    package static func shutDown(_ fd: Int32) { _ = shutdown(fd, Int32(SHUT_RDWR)) }

    @discardableResult
    package static func close(_ fd: Int32) -> Int32 { systemClose(fd) }

    /// The user at the other end of a unix socket, as the kernel says; nil
    /// when it does not.
    static func peerUser(_ fd: Int32) -> uid_t? {
        #if canImport(Darwin)
        var user: uid_t = 0
        var group: gid_t = 0
        return getpeereid(fd, &user, &group) == 0 ? user : nil
        #else
        var peer = PeerCredentials(pid: 0, uid: 0, gid: 0)
        var length = socklen_t(MemoryLayout<PeerCredentials>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &peer, &length) == 0,
            length == socklen_t(MemoryLayout<PeerCredentials>.size), peer.pid > 0
        else { return nil }
        return peer.uid
        #endif
    }

    #if !canImport(Darwin)
    /// `struct ucred`, which glibc declares only under `_GNU_SOURCE`.
    private struct PeerCredentials {
        var pid: pid_t
        var uid: uid_t
        var gid: gid_t
    }
    #endif
}

private func systemBind(_ fd: Int32, _ address: UnsafePointer<sockaddr>, _ length: socklen_t) -> Int32 {
    bind(fd, address, length)
}

private func systemConnect(_ fd: Int32, _ address: UnsafePointer<sockaddr>, _ length: socklen_t) -> Int32 {
    connect(fd, address, length)
}

private func systemListen(_ fd: Int32, _ backlog: Int32) -> Int32 { listen(fd, backlog) }

private func systemAccept(_ fd: Int32) -> Int32 { accept(fd, nil, nil) }

private func systemClose(_ fd: Int32) -> Int32 { close(fd) }
