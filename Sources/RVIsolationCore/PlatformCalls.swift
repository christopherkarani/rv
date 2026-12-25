#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Calls that the two systems spell differently, under one name each.
package enum PlatformCalls {
    /// A stream socket of `family` (`AF_UNIX`, `AF_INET`), below 0 when
    /// there is none, with `errno`.
    package static func streamSocket(_ family: Int32) -> Int32 {
        #if canImport(Darwin)
        socket(family, SOCK_STREAM, 0)
        #else
        socket(family, Int32(SOCK_STREAM.rawValue), 0)
        #endif
    }

    /// The user at the other end of a connected Unix socket, as the kernel
    /// recorded it when the connection was made.
    package static func peerUser(_ socket: Int32) -> uid_t? {
        #if canImport(Darwin)
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(socket, &uid, &gid) == 0 ? uid : nil
        #else
        return peer(socket)?.user
        #endif
    }

    #if os(Linux)
    /// The C `struct ucred`, which Swift's Glibc module leaves out.
    private struct SocketCredentials {
        var process: pid_t = 0
        var user: uid_t = 0
        var group: gid_t = 0
    }

    /// The process that connected the other end of a Unix socket, or began
    /// to listen on it, and its user. The process may be gone by now.
    package static func peer(_ socket: Int32) -> (process: pid_t, user: uid_t)? {
        var peer = SocketCredentials()
        var length = socklen_t(MemoryLayout<SocketCredentials>.size)
        // A socket nobody connected to has no process: pid 0.
        guard getsockopt(socket, SOL_SOCKET, SO_PEERCRED, &peer, &length) == 0,
            length == socklen_t(MemoryLayout<SocketCredentials>.size), peer.process > 0
        else { return nil }
        return (peer.process, peer.user)
    }
    #endif

    /// Best effort, and only on the Mac: every send passes `MSG_NOSIGNAL`
    /// as well, which is all that Linux has.
    package static func ignoreBrokenPipe(_ socket: Int32) {
        #if canImport(Darwin)
        var one: Int32 = 1
        _ = setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
    }

    /// `handler` for a signal, with nothing blocked and no flags.
    package static func signalAction(_ handler: @escaping @convention(c) (Int32) -> Void) -> sigaction {
        var action = emptyAction()
        #if canImport(Darwin)
        action.__sigaction_u.__sa_handler = handler
        #else
        action.__sigaction_handler.sa_handler = handler
        #endif
        return action
    }

    /// `SIG_IGN`.
    package static func ignoringAction() -> sigaction {
        var action = emptyAction()
        #if canImport(Darwin)
        action.__sigaction_u.__sa_handler = SIG_IGN
        #else
        action.__sigaction_handler.sa_handler = SIG_IGN
        #endif
        return action
    }

    private static func emptyAction() -> sigaction {
        var action = sigaction()
        sigemptyset(&action.sa_mask)
        action.sa_flags = 0
        return action
    }

    /// The size of the terminal at `terminal`, either end of it.
    package static func windowSize(_ terminal: Int32) -> winsize? {
        var size = winsize()
        return ioctl(terminal, UInt(TIOCGWINSZ), &size) == 0 ? size : nil
    }

    package static func setWindowSize(_ terminal: Int32, _ size: winsize) -> Bool {
        var size = size
        return ioctl(terminal, UInt(TIOCSWINSZ), &size) == 0
    }

    /// The foreground process group of the terminal at `terminal`.
    package static func foregroundGroup(_ terminal: Int32) -> pid_t? {
        var group: pid_t = -1
        return ioctl(terminal, UInt(TIOCGPGRP), &group) == 0 && group > 1 ? group : nil
    }
}
