import Dispatch

/// A hook request's own thread: a task executor over a private serial
/// Dispatch queue.
///
/// A hook's answer must not wait for the Swift cooperative pool (one thread
/// per core). When other work holds every pool thread (a loaded Mac,
/// parallel CI tests, blocked judge callers), a job queued there can wait
/// seconds, and the C client's own timeout answers first. A serial queue
/// gets a thread of its own whenever it has work (Dispatch overcommits
/// serial queues), so a task that prefers this executor (`Task
/// (executorPreference:)`, `withTaskExecutorPreference`) runs, and default
/// actors it visits run for it, without that wait. One lane serves one task
/// at a time: the door and its evaluation each take their own.
final class HookLane: TaskExecutor {
    private let queue: DispatchQueue

    init(_ label: String) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        // The closure holds the lane until its job has run.
        // unsafe: the job runs once, here, on the executor it was enqueued
        // on, and the closure keeps that executor alive while it runs.
        queue.async { unsafe job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }

    /// The queue that fires `HookDoor`'s deadline stops: serial, so it has
    /// its own thread, and never the cooperative pool.
    private static let alarms = DispatchQueue(label: "rv.hook.deadline", qos: .userInteractive)

    /// Calls `fire` at `deadline` on `alarms`. There is nothing to cancel:
    /// `fire` must be safe to call after the race it ends is over.
    static func alarm(at deadline: ContinuousClock.Instant, _ fire: @escaping @Sendable () -> Void) {
        let wait = max(.zero, deadline - ContinuousClock.now)
        alarms.asyncAfter(deadline: .now() + dispatchInterval(wait), execute: fire)
    }
}
