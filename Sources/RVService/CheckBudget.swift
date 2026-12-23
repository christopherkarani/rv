import Foundation
import RVDomain

/// CPU time the calling thread has used.
enum ThreadCPUClock {
    /// `.zero` when the platform has no thread clock: nothing is charged,
    /// and a `CheckBudget`'s wall backstop alone ends the check.
    static func now() -> Duration {
        var spec = timespec()
        // unsafe: `&` passes pointers to locals (`spec`) that outlive the call.
        guard unsafe clock_gettime(CLOCK_THREAD_CPUTIME_ID, &spec) == 0 else { return .zero }
        return .seconds(Int64(spec.tv_sec)) + .nanoseconds(Int64(spec.tv_nsec))
    }
}

/// One check's time allowance, counted in CPU time of the thread running
/// it: a loaded host (time spent descheduled) no longer ends a check early
/// and turns an ordinary command unanalyzable. A wall-clock backstop still
/// ends every check. Either end makes the check's result indeterminate,
/// never allow; the check reads `inTime` at its loop and phase boundaries.
///
/// The check must run synchronously on one thread: CPU time is per thread.
struct CheckBudget {
    let cpu: Duration
    let wallDeadline: ContinuousClock.Instant
    private let cpuStart: Duration
    private let cpuNow: () -> Duration
    private let wallNow: () -> ContinuousClock.Instant

    init(
        cpu: Duration,
        wallDeadline: ContinuousClock.Instant,
        cpuNow: @escaping () -> Duration = ThreadCPUClock.now,
        wallNow: @escaping () -> ContinuousClock.Instant = { .now }
    ) {
        self.cpu = cpu
        self.wallDeadline = wallDeadline
        self.cpuNow = cpuNow
        self.wallNow = wallNow
        cpuStart = cpuNow()
    }

    /// False once the CPU allowance or the wall backstop is spent.
    var inTime: Bool {
        cpuNow() - cpuStart < cpu && wallNow() < wallDeadline
    }

    /// The wall backstop of a check: the deadline of the hook call it
    /// serves (`HookDeadline.serving`: past it nobody reads the reply), or,
    /// with no hook call, `fallback` from `now`.
    static func wallBackstop(fallback: Duration, now: ContinuousClock.Instant = .now) -> ContinuousClock.Instant {
        HookDeadline.serving?.expiresAt ?? now.advanced(by: fallback)
    }
}

/// rvd's cooperative stop for a hookEvaluate whose hook has stopped
/// waiting (`HookDeadline` passed). Policy, screen and judge steps ask
/// `passed` at their boundaries and inside long loops, and end in `result`
/// instead of running on and queueing later calls behind them. Nothing is
/// killed: each step stops at its next check.
///
/// `result` is indeterminate, never allow. On the request's task the next
/// `HookDeadline.permitsSideEffects` trips the deadline, so no denial row,
/// grant spend, pending row or unlock code follows, and `HookDoor`
/// replies with the timeout deny.
enum HookCutoff {
    /// True once the serving hook call's deadline has passed: the asking
    /// step stops reading, and the call is marked cut short
    /// (`HookDeadline.markCutShort`). Trips nothing. False with no hook
    /// call bound (rvd's other doors, `rv test`).
    static var passed: Bool {
        guard let serving = HookDeadline.serving, serving.hasPassed else { return false }
        serving.markCutShort()
        return true
    }

    /// What a dropped step ends in: a spent budget.
    static let result = EvaluationResult(outcome: .indeterminate(.budgetExhausted))
}
