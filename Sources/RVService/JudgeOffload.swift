import Dispatch

/// Runs synchronous judge work (model load wait, CoreML inference, the
/// script check's file reads) on a Dispatch queue instead of the caller's
/// thread.
///
/// The judge path blocks: a cold load can hold a caller up to
/// `JudgeRuntime.loadWait` (5 s in rvd) and inference serializes on the
/// model. On the Swift cooperative pool (one thread per core), a handful of
/// concurrent cold hooks would park every pool thread, stalling Hello, the
/// idle watchdog and every other request until the load lands. A queue
/// gets its own threads; the awaiting task suspends and frees its pool
/// thread (or its actor) meanwhile.
///
/// Two deadlines go into `body`, and they differ on purpose:
/// - `JudgeAdmission.deadline` bounds the judge only: the calling task's
///   hook deadline, or else `judgeBudget` counted from when `body` starts
///   (rvd's non-hook doors). Anchoring at body start keeps time the task
///   spent waiting for the pool or this queue out of the judge's budget.
/// - `hookDeadline` is the hook deadline alone. Pattern search reads it, so
///   only an evaluation whose hook client has given up stops searching; a
///   non-hook evaluation keeps `PatternBudget`'s own ceiling.
enum JudgeOffload {
    private static let queue = DispatchQueue(
        label: "rv.judge", qos: .userInitiated, attributes: .concurrent)

    /// The judge budget rvd's non-hook doors bind (SDK evaluate, explain,
    /// classify, the agent bridge, approval-path peeks): one hook budget,
    /// so a stuck prediction answers `late` (review) at about
    /// `nonHookBudget - JudgeAdmission.replyMargin` instead of holding the
    /// caller, a model slot, or the circuit's half-open trial.
    static let nonHookBudget: Duration = HookDeadline.budget

    /// A judge budget for a caller with no hook deadline. Read only by
    /// `run`; a hook deadline wins over it.
    @TaskLocal static var judgeBudget: Duration?

    /// The hook deadline of the request `body` serves, if any. `run` binds
    /// it on the Dispatch thread, where `HookDeadline.current` is not
    /// visible. Never a non-hook judge budget.
    @TaskLocal static var hookDeadline: ContinuousClock.Instant?

    /// The `HookDeadline` itself, for `HookDeadline.serving` on the
    /// Dispatch thread: checks there stop once the hook stopped waiting.
    @TaskLocal static var hookCall: HookDeadline?

    static func run<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        let serving = HookDeadline.current
        let hook = serving?.expiresAt
        let budget = judgeBudget
        // `HookTiming` is task-local too: rebind it on the queue thread and
        // count the wait for that thread.
        let timing = HookTiming.current
        // So is `DecisionCall`: judge-log rows built in `body` read it to
        // name their hook call (`rv tune` pairs on it).
        let call = DecisionCall.current
        // The managed-policy test seam is task-local as well: without the
        // rebind, a gather on the queue thread reads the installed bundle
        // instead of the state a test bound (nil in production).
        let managed = ManagedGate.override
        // And the copy budget and the secret look's time a test set.
        let copyBudget = UndoHookPoint.budget
        let lookTime = SecretFolderLook.allowance
        let enqueued = ContinuousClock.now
        // A hook call's work runs on a serial queue of its own, which always
        // gets a thread (`HookLane`): it must not wait behind other callers'
        // blocking work on the shared queue until its deadline has passed.
        // Hook calls are bounded by `HookAdmission`, the model by
        // `JudgeAdmission`.
        let target = serving == nil ? queue : DispatchQueue(label: "rv.judge.hook", qos: .userInitiated)
        return await withCheckedContinuation { continuation in
            target.async {
                timing?.add(.offloadWait, ContinuousClock.now - enqueued)
                let judge = hook ?? budget.map { ContinuousClock.now.advanced(by: $0) }
                let value = HookTiming.$current.withValue(timing) {
                    DecisionCall.$current.withValue(call) {
                        ManagedGate.$override.withValue(managed) {
                            $hookDeadline.withValue(hook) {
                                $hookCall.withValue(serving) {
                                    UndoHookPoint.$budget.withValue(copyBudget) {
                                        SecretFolderLook.$allowance.withValue(lookTime) {
                                            JudgeAdmission.$deadline.withValue(judge) { body() }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                continuation.resume(returning: value)
            }
        }
    }
}
