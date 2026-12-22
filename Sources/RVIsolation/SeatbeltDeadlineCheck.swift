#if os(macOS)
import Darwin

/// What the watch finds when a runtime's deadline arrives.
enum SeatbeltDeadlineCheck: Equatable {
    /// The leader had already exited, with this status; it was reaped here.
    case exited(Int32)
    /// The leader is still running: the deadline stops it.
    case running
}

/// Reaps the leader if it exited before the deadline check, so a runtime
/// that ended on its own at the deadline's edge keeps its status instead
/// of being reported as stopped by the deadline.
func seatbeltDeadlineCheck(root: pid_t) -> SeatbeltDeadlineCheck {
    var status: Int32 = 0
    guard waitpid(root, &status, WNOHANG) == root else { return .running }
    return .exited(exitStatus(status))
}

/// The exit code a `waitpid` status carries, or the signal that ended it.
func exitStatus(_ status: Int32) -> Int32 {
    let waited = status & 0o177
    if waited == 0 {
        return (status >> 8) & 0xff
    }
    if waited != 0o177 {
        return waited
    }
    return status
}

#endif
