import Foundation
import RVDomain
import RVEngine
import RVFileStore
import RVHistory
import RVLaya
import RVPolicy

extension JudgeRuntime {
    /// `unavailable` is the packs-only floor, an allow without a judge. It
    /// comes only from genuine absence: the selected bundle dir is gone
    /// (ENOENT), or no Core ML on this platform. A selected bundle that is
    /// there but cannot load (no model, corrupt config or tokenizer, an
    /// uncheckable path) is `refused` (review, doctor-visible); a loaded judge that
    /// cannot answer this input is `failed` (fail-closed Ask).
    ///
    /// `warming` is a load still in progress past the bounded wait. It goes
    /// to a human (review), never packs-only: a same-user agent could
    /// otherwise kill rvd to buy an unjudged window.
    ///
    /// `busy` is a request `JudgeAdmission` turned away (queue full, or its
    /// hook deadline passed while waiting for the model). Review for the
    /// same reason: flooding the judge must not buy an unjudged allow.
    ///
    /// `late` is a prediction (in-process or in the pool) that did not
    /// answer before its caller's cutoff, or a request turned away behind a
    /// stalled one. `circuitOpen` is the judge skipped by `JudgeCircuit`
    /// after repeated failures. `unreachable` is a pool that gave no
    /// authenticated answer at all (not running, not verifiable, refused).
    /// All go to review like `busy`: a failing, killed or impersonated judge
    /// must never buy an allow.
    ///
    /// `refused` is a judge that would not touch Core ML (cache volume nearly
    /// full, a compiled model it could not verify, a load that failed after
    /// its retry), in rvd or in a pool worker. Review, never packs-only:
    /// filling the disk or poisoning a cache must not buy one.
    enum JudgeRun: Sendable {
        case verdict(LayaVerdict)
        case unavailable(String)
        case failed
        case warming
        case busy
        case late
        case circuitOpen(retryIn: Duration)
        case unreachable
        case refused(String)
    }

    static func runJudge(
        command: String,
        context: JudgeContext,
        engine: JudgeEngine,
        bundle: URL,
        wait: Duration? = loadWait,
        onLate: @escaping @Sendable (JudgeRun, Duration) -> Void = { _, _ in },
        slot: JudgeSlot = slot
    ) -> JudgeRun {
        #if canImport(CoreML)
        return throughCircuit {
            // A cold load keeps its own bound (`loadWait`), cut to the hook
            // deadline less headroom; only the wait for the model slot after
            // it is held to `JudgeAdmission.waitBudget`.
            let deadline = JudgeAdmission.deadline
            let wait = JudgeAdmission.loadWait(
                wait, until: deadline.map { $0 - JudgeAdmission.inferenceHeadroom })
            do {
                switch engine {
                case .laya:
                    let judge = try HookTiming.measure(.judgeLoad) { try slot.stockJudge(bundleDir: bundle, wait: wait) }
                    return admitted(until: deadline, onLate: onLate) {
                        do { return .verdict(try judge.judge(command)) }
                        catch let refusal as any CoreMLRefusal { return .refused(refusal.reason) }
                        catch { return .failed }
                    }
                case .ft:
                    let judge = try HookTiming.measure(.judgeLoad) { try slot.ftJudge(bundleDir: bundle, wait: wait) }
                    return admitted(until: deadline, onLate: onLate) {
                        do { return .verdict(try judge.judge(command, context: context)) }
                        catch let refusal as any CoreMLRefusal { return .refused(refusal.reason) }
                        catch { return .failed }
                    }
                }
            } catch {
                return loadFailureRun(error)
            }
        }
        #else
        return .unavailable("CoreML unavailable on this platform")
        #endif
    }

    /// What a judge load that threw means. Only genuine absence
    /// (`LayaError.bundleMissing`: the selected bundle dir is gone, ENOENT)
    /// is `.unavailable`, the packs-only floor that allows. A bundle that is
    /// there but incomplete, corrupt, unreadable or uncheckable, and any
    /// error not named here, refuses (review): an agent can provoke those.
    static func loadFailureRun(_ error: any Error) -> JudgeRun {
        switch error {
        case JudgeLoadError.warming:
            return .warming
        case let refusal as any CoreMLRefusal:
            return .refused(refusal.reason)
        case LayaError.bundleMissing(let why):
            return .unavailable(why)
        case LayaError.predictionFailed:
            return .failed
        case LayaError.badBundle(let why), LayaError.modelUnavailable(let why):
            return .refused(bundleRefusal(why))
        default:
            return .refused(bundleRefusal("load failed: \(error)"))
        }
    }

    /// Refusal reason for a selected bundle that could not load. It reaches
    /// the agent: it sends the agent to the owner, never to a repair.
    static func bundleRefusal(_ why: String) -> String {
        "Laya judge: the installed judge bundle could not be loaded (\(why)); judged calls go to review "
            + "until the owner repairs it. Ask the owner to run `rv doctor`."
    }

    /// Inference through the live admission, bounded by this request's hook
    /// deadline. The model load is not admitted: it is single-flight and
    /// has its own bounded wait (`loadWait`). A turn-away behind a stalled
    /// prediction is `late`, not `busy`: the judge is failing, not full.
    static func admitted(
        through admission: JudgeAdmission = .live,
        until deadline: ContinuousClock.Instant? = JudgeAdmission.deadline,
        since: ContinuousClock.Instant = .now,
        onLate: @escaping @Sendable (JudgeRun, Duration) -> Void = { _, _ in },
        _ inference: @escaping @Sendable () -> JudgeRun
    ) -> JudgeRun {
        // Admission wait and inference are timed apart for `HookTiming`.
        // Inference runs on the admission's own thread, where the
        // task-local timing is not bound: capture it here.
        let timing = HookTiming.current
        let entered = ContinuousClock.now
        let outcome = admission.run(until: deadline, since: since, onLate: onLate) {
            let predicting = ContinuousClock.now
            timing?.add(.judgeAdmission, predicting - entered)
            defer { timing?.add(.judgePredict, ContinuousClock.now - predicting) }
            return inference()
        }
        switch outcome {
        case .answered(let run): return run
        case .turnedAway(let stalled):
            timing?.add(.judgeAdmission, ContinuousClock.now - entered)
            return stalled ? .late : .busy
        case .late: return .late
        }
    }

    /// Runs `attempt` unless the circuit is open, and feeds its outcome
    /// back. An open circuit answers `circuitOpen` without touching the
    /// model, its load or its admission.
    static func throughCircuit(
        _ circuit: JudgeCircuit = .live, _ attempt: () -> JudgeRun
    ) -> JudgeRun {
        switch circuit.admit() {
        case .skip(let retryIn):
            return .circuitOpen(retryIn: retryIn)
        case .proceed(let trial):
            let run = attempt()
            circuit.record(circuitOutcome(run), trial: trial)
            return run
        }
    }

    /// Which judge runs count against it (see `JudgeCircuitBreaker`).
    static func circuitOutcome(_ run: JudgeRun) -> JudgeCircuitBreaker.Outcome {
        switch run {
        case .verdict: .success
        case .late, .failed, .unreachable: .failure
        case .warming, .busy, .unavailable, .circuitOpen, .refused: .neutral
        }
    }

    /// Whole seconds until the circuit retries, rounded up, at least 1.
    static func retrySeconds(_ retryIn: Duration) -> Int64 {
        let (seconds, attoseconds) = retryIn.components
        return max(1, seconds + (attoseconds > 0 ? 1 : 0))
    }
}
