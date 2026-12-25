#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

extension SecretGateway {
    /// What a failed `poll` or `accept` means for the accept loop. Only a
    /// descriptor that is no longer a listener ends it. A client that reset
    /// its connection first ends only that connection. A shortage (no free
    /// descriptors or memory) passes, so the loop waits and tries again.
    enum AcceptFailure: Equatable {
        case retry, pause, stop

        init(_ code: Int32) {
            switch code {
            case EINTR, EAGAIN, EWOULDBLOCK, ECONNABORTED: self = .retry
            case EBADF, EINVAL, ENOTSOCK, EOPNOTSUPP: self = .stop
            default: self = .pause
            }
        }
    }

    /// False when the loop ends. Waits out a shortage before saying yes.
    static func shouldAcceptAgain(after code: Int32) -> Bool {
        switch AcceptFailure(code) {
        case .retry: return true
        case .pause:
            usleep(100_000)
            return true
        case .stop: return false
        }
    }
}
