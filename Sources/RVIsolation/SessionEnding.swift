#if os(macOS) || os(Linux)
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import RVDomain
import RVIsolationCore
import Synchronization

// How the processes of one run are ended and collected (`SessionSupervisor`).

extension LiveSeatbeltChild {
    /// Whether the leader is a cage's helper, which ends what it started
    /// and says so (``AgentCageEnd``).
    var endsItself: Bool { session.backend == .landlock }

    /// A run in the lighter box ended without its helper saying that nothing
    /// of it is left. What it left could still write in the box's copy.
    var mayHaveLeftSomething: Bool { leftSomething.withLock { $0 } }

    func markLeftSomething() {
        leftSomething.withLock { $0 = true }
    }

    /// Stops it from another thread than its watch, which finds it over and
    /// collects it.
    func stop() {
        if endsItself {
            _ = kill(pid, SIGTERM)
        } else {
            _ = stopOwnedSession(leader: pid, reap: false)
        }
    }

    /// Ends it, waits, and collects it: a start that failed.
    func end(budget: TimeInterval = DiskImageCancelBudget.sessionDeathWait) -> Bool {
        if endsItself { AgentCageEnd.ask(pid, limit: AgentCageEnd.limit) }
        terminateSession(pgid: pid, also: [pid])
        return waitUntilSessionIsDead(pgid: pid, also: [pid], budget: budget)
    }
}

func terminateSession(pgid: pid_t, also pids: Set<pid_t>) {
    if pgid > 1 {
        _ = kill(-pgid, SIGKILL)
    }
    for pid in pids where pid > 1 {
        _ = kill(pid, SIGKILL)
    }
}

/// After SIGKILL, poll `waitpid(WNOHANG)` for a short bound. A blocking
/// `waitpid` does not return when the leader is stuck in disk I/O.
/// `budget` is the leader-reap cap, already shortened by time spent since
/// cancel so this poll cannot run and then leave a full detach clock.
func reapLeaderStatus(
    _ pid: pid_t,
    budget: TimeInterval = DiskImageCancelBudget.leaderReap
) -> Int32? {
    let deadline = Date().addingTimeInterval(max(0, budget))
    while true {
        var status: Int32 = 0
        let waited = waitpid(pid, &status, WNOHANG)
        if waited == pid {
            return SecretRunExit.code(waitStatus: status)
        }
        if waited < 0, errno == ECHILD {
            return nil
        }
        if Date() >= deadline { return nil }
        usleep(10_000)
    }
}

func waitUntilSessionIsDead(
    pgid: pid_t,
    also pids: Set<pid_t>,
    reap: Bool = true,
    budget: TimeInterval = DiskImageCancelBudget.sessionDeathWait
) -> Bool {
    let deadline = Date().addingTimeInterval(max(0, budget))
    // Always one reap+terminate pass, even at a zero budget: a leader
    // that already took SIGKILL is a zombie until `waitpid`, and the
    // kill-based checks below read a zombie as alive.
    while true {
        if reap {
            var status: Int32 = 0
            _ = waitpid(pgid, &status, WNOHANG)
        }
        terminateSession(pgid: pgid, also: pids)
        let gone = pids.allSatisfy { processIsGone($0) || (reap == false && sessionLeaderHasExited($0)) }
        if processGroupIsEmpty(pgid), gone {
            return true
        }
        if Date() >= deadline { break }
        usleep(10_000)
    }
    let gone = pids.allSatisfy { processIsGone($0) || (reap == false && sessionLeaderHasExited($0)) }
    return processGroupIsEmpty(pgid) && gone
}

/// SIGKILL the session leader's group.
/// `reap: false` does not `waitpid`, so the watch thread still collects the status.
func stopOwnedSession(leader: pid_t, reap: Bool = true) -> Bool {
    terminateSession(pgid: leader, also: [leader])
    if reap == false {
        return sessionLeaderHasExited(leader) || processIsGone(leader)
    }
    return waitUntilSessionIsDead(pgid: leader, also: visibleSessionPIDs(root: leader).union([leader]))
}

func processGroupIsEmpty(_ pgid: pid_t) -> Bool {
    guard pgid > 1 else { return false }
    return kill(-pgid, 0) == -1 && errno == ESRCH
}

func processIsGone(_ pid: pid_t) -> Bool {
    guard pid > 1 else { return true }
    if kill(pid, 0) == 0 {
        return false
    }
    return errno == ESRCH
}
#endif
