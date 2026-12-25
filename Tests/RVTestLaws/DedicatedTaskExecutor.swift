import Dispatch

/// Runs a task's jobs, and the default actors it calls, on one serial
/// Dispatch queue instead of the cooperative pool. Swift Testing runs
/// `@Test` bodies on that pool, so thousands of queued tests, or a few that
/// block, can keep a new task off it for a minute or more. A deadline that
/// starts before the task does then passes with nothing run, and a clock
/// stopped only after the task gets a pool thread back includes that wait.
///
///     await withTaskExecutorPreference(DedicatedTaskExecutor(label: "rv.test.x")) { … }
///
/// Child tasks inherit it. Not for work that blocks: the queue is serial.
public final class DedicatedTaskExecutor: TaskExecutor {
    private let queue: DispatchQueue

    public init(label: String) {
        queue = DispatchQueue(label: label)
    }

    public func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let executor = asUnownedTaskExecutor()
        queue.async {
            job.runSynchronously(on: executor)
        }
    }
}
