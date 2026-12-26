import Foundation
import RVDomain
import RVEngine
import RVFileStore
import RVHistory
import RVLaya
import RVPolicy

/// Laya judge wiring for the gated evaluate door.
///
/// One config knob (~/.config/rv/config.json): `guard.mode`: `enforce`
/// (default) | `observe`. `RV_GUARD_MODE=enforce` may pin enforce; the
/// environment never loosens to observe.
/// Engine knob: `judge.engine` / `RV_JUDGE_ENGINE`: `ft` | `laya`.
///
/// Engine resolution: an explicit engine (env, then config) always wins,
/// even when its bundle is missing — a missing bundle for the SELECTED
/// engine is packs-only with an `engine-missing` log note, never
/// fail-closed. With no explicit engine the fine-tuned judge is the
/// default whenever its bundle dir is there at all (a broken one refuses
/// on load; it is never skipped); otherwise the gate falls back to the
/// stock Laya bundle. Each engine is
/// slot-cached separately.
///
/// The judge runs whenever the selected engine's bundle is installed: it
/// binds in enforce mode and only logs in observe mode. No bundle means
/// packs-only (doctor reports it). In enforce mode the judge only sees
/// calls the packs allowed; a pack deny is a floor it cannot lower. A judge
/// that cannot read a call sends it to Ask under `guard.stops: full`; on the
/// lean stop list it runs, logged as not read (`JudgeNotRead`). In observe mode the door
/// always allows and logs what enforcement would have done. Evidence:
/// docs/plans/laya-judge-decision-record.md.
public enum JudgeRuntime {
    static let slot = JudgeSlot()

    static let ftBundleName = "laya-ft-v2-coreml"
    static let stockBundleName = "laya-multilingual-coreml"

    public static func thresholds(provenance: ActionProvenance) -> (block: Double, review: Double) {
        provenance.isUntrusted ? (0.6, 0.30) : (0.8, 0.45)
    }

    /// The mode one evaluation from `host` runs under: per-host resolution,
    /// then the organization pin (`ManagedGate.guardMode`). The file door
    /// reads it once per evaluation; the shell doors read it through
    /// `EvaluationInputs`.
    static func effectiveGuardMode(
        home: HomeDirectory?,
        host: LedgerHost,
        environment: [String: String],
        config: GuardConfig
    ) -> GuardMode {
        let hookHost: HookHost?
        switch host {
        case .tty: hookHost = nil
        case .hook(let hook): hookHost = hook
        }
        return ManagedGate.guardMode(
            GuardModeResolution.resolve(config, host: hookHost, environment: environment, now: Date()), home: home)
    }

    /// Testable engine resolution. `config` is injected (only
    /// `judge.engine` is read); `bundleExists` probes whether an engine's
    /// bundle validates on disk, so tests need no HOME.
    ///
    /// Precedence: `judge.engine` > FT-if-installed > stock. An explicit
    /// engine whose bundle is missing still wins (`bundlePresent` false):
    /// the gate goes packs-only with an `engine-missing` note rather than
    /// failing closed or silently switching engines.
    ///
    /// The launch environment is never read here (`RV_JUDGE_ENGINE`,
    /// `RV_FT_BUNDLE`, `RV_LAYA_BUNDLE`): rvd inherits it from
    /// launchd/systemd, which a same-user agent can edit, and picking a
    /// missing or foreign bundle disables or replaces the judge. Engine and
    /// bundle belong to the owner's config and install, like `guard.mode`.
    static func resolveEngine(
        config: GuardConfig,
        bundleExists: (JudgeEngine) -> Bool
    ) -> (engine: JudgeEngine, bundlePresent: Bool) {
        let resolved = resolveEngine(config: config) { bundleExists($0) ? () : nil }
        return (resolved.engine, resolved.bundle != nil)
    }

    /// The one precedence ladder. `bundle` probes each engine at most once.
    static func resolveEngine<Bundle>(
        config: GuardConfig,
        bundle: (JudgeEngine) -> Bundle?
    ) -> (engine: JudgeEngine, bundle: Bundle?) {
        if let explicit = config.judgeEngine {
            return (explicit, bundle(explicit))
        }
        if let ft = bundle(.ft) { return (.ft, ft) }
        return (.laya, bundle(.laya))
    }

    /// Engine and validated bundle from already-read config. Only the
    /// bundle directories are probed.
    static func selection(
        home: HomeDirectory?,
        config: GuardConfig
    ) -> JudgeSelection {
        // The judge is opt-in (`judge.mode` unset or `off`): no bundle probe,
        // no model load, no judge-log row. Engine is kept for display only.
        guard config.judgeRuns else {
            return JudgeSelection(
                engine: config.judgeEngine ?? .ft, bundle: nil,
                shadow: true, enabled: false)
        }
        let resolved = resolveEngine(config: config) { engine -> URL? in
            switch engine {
            case .ft: return ftBundleDir(home: home)
            case .laya: return bundleDir(home: home)
            }
        }
        return JudgeSelection(
            engine: resolved.engine, bundle: resolved.bundle,
            shadow: config.judgeDecides == false, enabled: true)
    }

    /// The engine that will actually run, with its validated bundle dir.
    /// Nil when the selected engine's bundle is missing — the caller goes
    /// packs-only (never fail-closed; see `apply`).
    static func resolvedJudge(home: HomeDirectory?, config: GuardConfig) -> (engine: JudgeEngine, bundle: URL)? {
        let selected = selection(home: home, config: config)
        guard selected.enabled, let bundle = selected.bundle else { return nil }
        return (selected.engine, bundle)
    }

    /// String seam over `judgeContext` for RVServiceTests.
    static func judgeContextLines(cwd: WorkingDirectory?) -> [String] {
        judgeContext(cwd: cwd).lines()
    }

    /// String/bool seam over `contextIsPartial` (same reason as above).
    static func judgeContextPartial(cwd: WorkingDirectory?) -> Bool {
        contextIsPartial(judgeContext(cwd: cwd))
    }

    /// True while any context field is unknown. Always true in v1 (git
    /// counts are never probed), so judge-log rows carry it until v2 wires
    /// more signals.
    static func contextIsPartial(_ context: JudgeContext) -> Bool {
        context.cwdInsideRepo == nil || context.gitUntracked == nil
            || context.gitModified == nil || context.gitStaged == nil
    }

    static func noteFor(_ base: String?, contextPartial: Bool) -> String? {
        switch (base, contextPartial) {
        case (nil, false): return nil
        case (nil, true): return "context: partial"
        case (let b?, false): return b
        case (let b?, true): return b + "; context: partial"
        }
    }

    /// Enforce path: judge may raise a pack-allow. Deny untouched.
    ///
    /// `allowSafeLane` is false when a package script the command runs is
    /// not itself safe-lane: the command then reaches the judge (or the
    /// packs-only floor). An unresolved script graph never gets here: the
    /// door floors it to indeterminate first. `isPeek` only tags the log row.
    /// The log row is returned, not written; nil when the judge is not
    /// consulted (a pack deny).
    static func apply(
        to result: EvaluationResult,
        command: ShellCommand,
        inputs: EvaluationInputs,
        judge: any JudgePort,
        provenance: ActionProvenance,
        now: Date,
        cwd: WorkingDirectory?,
        allowSafeLane: Bool,
        isPeek: Bool,
        unread: Unread = .review,
        lateLog: (@Sendable (GatedEffect.JudgeLogRow) -> Void)? = nil
    ) -> (result: EvaluationResult, log: GatedEffect.JudgeLogRow?) {
        guard case .allow = result.decision else { return (result, nil) }
        guard inputs.judge.enabled else {
            // Opted out: exactly the no-judge answer, with no judge-log row.
            return (packsOnlyFloor(result, command: command), nil)
        }
        if inputs.judge.shadow {
            // Shadow judge (`judge.mode` not `live`): the call gets what
            // enforce gives with no judge (`packsOnlyFloor`); the judge's
            // opinion only reaches the judge log.
            let log = shadow(
                result, command: command, inputs: inputs, judge: judge,
                provenance: provenance, now: now, cwd: cwd, allowSafeLane: allowSafeLane,
                isPeek: isPeek, lateLog: lateLog)
            return (packsOnlyFloor(result, command: command), log)
        }
        let context = judgeContext(cwd: cwd)
        let partial = contextIsPartial(context)
        let selection = inputs.judge
        if allowSafeLane, SafeCommandLane.isSafe(command.rawValue) {
            return (result, logRow(
                guardMode: inputs.guardMode, subject: .live(result),
                verdict: nil, action: nil, engine: selection.engine,
                note: noteFor("safe-lane", contextPartial: partial), now: now, isPeek: isPeek
            ))
        }
        // Bundle-missing for the SELECTED engine is packs-only with an
        // engine-missing note — NOT fail-closed. Fail-closed Ask applies
        // only when a loaded judge errors mid-prediction (`.failed`).
        // A selected bundle dir that is gone (ENOENT) is unavailable:
        // packs-only plus a note. A selected bundle that is there
        // but cannot load (corrupt, unreadable, uncheckable), or Core ML
        // failing on a model that is there, refuses (review): an agent can
        // provoke those (`loadFailureRun`).
        guard let bundle = selection.bundle else {
            return (packsOnlyFloor(result, command: command), logRow(
                guardMode: inputs.guardMode, subject: .live(result),
                verdict: nil, action: nil, engine: selection.engine,
                note: noteFor("engine-missing", contextPartial: partial), now: now, isPeek: isPeek
            ))
        }
        let run = judge.judge(JudgeCall(
            command: command.rawValue, context: context,
            engine: selection.engine, bundle: bundle,
            onLateResult: lateLog.map { log in
                lateResultLogger(
                    over: result, observing: false, provenance: provenance, guardMode: inputs.guardMode,
                    engine: selection.engine, contextPartial: partial, isPeek: isPeek, unread: unread, log: log)
            }
        ))
        let reading = read(run, over: result, provenance: provenance)
        if unread == .runs, isUnread(run) {
            // Lean: it runs, and the row says the judge did not read it.
            let ran = notRead(result, run: run)
            return (ran, logRow(
                guardMode: inputs.guardMode, subject: .wouldBe(ran), verdict: nil, action: nil, engine: selection.engine,
                note: noteFor(notReadLogNote(reading.note), contextPartial: partial), now: now, isPeek: isPeek))
        }
        let row = logRow(
            guardMode: inputs.guardMode, subject: .live(reading.outcome),
            verdict: reading.verdict, action: reading.action, engine: selection.engine,
            note: noteFor(reading.note, contextPartial: partial), now: now, isPeek: isPeek,
            operatingPoint: reading.operatingPoint
        )
        // Only enforce floors an unscored allow; the log keeps the pack
        // result, as for engine-missing above.
        if case .unavailable = run {
            return (packsOnlyFloor(reading.outcome, command: command), row)
        }
        return (reading.outcome, row)
    }

    /// Observe path: the would-be verdict as a log row, always allow.
    /// `wouldBe` is what enforcement would have returned before the Policy
    /// gate (the door records an observed denial row from it).
    ///
    /// Under a shadow judge the door does not call this: the would-be is
    /// the packs-only answer enforce gives, and the judge only reaches the
    /// log (`shadow`).
    static func observe(
        wouldBe result: EvaluationResult,
        command: ShellCommand,
        inputs: EvaluationInputs,
        judge: any JudgePort,
        provenance: ActionProvenance,
        now: Date,
        cwd: WorkingDirectory?,
        allowSafeLane: Bool,
        isPeek: Bool,
        lateLog: (@Sendable (GatedEffect.JudgeLogRow) -> Void)? = nil
    ) -> (result: EvaluationResult, wouldBe: EvaluationResult, floorsWouldBe: Bool, log: GatedEffect.JudgeLogRow) {
        let scored = score(
            result, command: command, inputs: inputs, judge: judge, provenance: provenance,
            cwd: cwd, allowSafeLane: allowSafeLane, isPeek: isPeek, lateLog: lateLog)
        return (result.observedAllow, scored.reading.outcome, scored.floorsWouldBe, logRow(
            guardMode: inputs.guardMode, subject: .wouldBe(scored.reading.outcome),
            verdict: scored.reading.verdict, action: scored.reading.action, engine: inputs.judge.engine,
            note: noteFor(scored.reading.note, contextPartial: scored.partial), now: now, isPeek: isPeek,
            operatingPoint: scored.reading.operatingPoint
        ))
    }

    /// Shadow judge (`judge.mode` not `live`), in every guard mode: the
    /// judge scores a pack-allow and its opinion is a judge-log row noted
    /// `shadow`, nothing else. It never decides, never raises an allow and
    /// never becomes an observe would-be or a denial row. Independent of
    /// `observe`, so either can change alone.
    static func shadow(
        _ result: EvaluationResult,
        command: ShellCommand,
        inputs: EvaluationInputs,
        judge: any JudgePort,
        provenance: ActionProvenance,
        now: Date,
        cwd: WorkingDirectory?,
        allowSafeLane: Bool,
        isPeek: Bool,
        lateLog: (@Sendable (GatedEffect.JudgeLogRow) -> Void)? = nil
    ) -> GatedEffect.JudgeLogRow {
        let scored = score(
            result, command: command, inputs: inputs, judge: judge, provenance: provenance,
            cwd: cwd, allowSafeLane: allowSafeLane, isPeek: isPeek, lateLog: lateLog)
        let note = ["shadow", scored.reading.note].compactMap(\.self).joined(separator: "; ")
        return logRow(
            guardMode: inputs.guardMode, subject: .wouldBe(scored.reading.outcome),
            verdict: scored.reading.verdict, action: scored.reading.action, engine: inputs.judge.engine,
            note: noteFor(note, contextPartial: scored.partial), now: now, isPeek: isPeek,
            operatingPoint: scored.reading.operatingPoint
        )
    }

    /// One judge reading of a pack-allow (none for a safe-lane command, a
    /// deny, or a missing bundle). `floorsWouldBe` marks where `apply`
    /// would take the packs-only floor (no bundle, or a judge that is
    /// unavailable). The callers that consume the would-be (`peekVerdict`
    /// for `rv test` / `rv explain`, `applyVerdict` for the SDK evaluate
    /// RPC) apply it; a plain `apply` or peek discards the would-be, so it
    /// skips the parse. The log row keeps the unfloored reading, as
    /// `apply`'s does.
    private static func score(
        _ result: EvaluationResult,
        command: ShellCommand,
        inputs: EvaluationInputs,
        judge: any JudgePort,
        provenance: ActionProvenance,
        cwd: WorkingDirectory?,
        allowSafeLane: Bool,
        isPeek: Bool,
        lateLog: (@Sendable (GatedEffect.JudgeLogRow) -> Void)?
    ) -> (reading: JudgeReading, floorsWouldBe: Bool, partial: Bool) {
        let context = judgeContext(cwd: cwd)
        let partial = contextIsPartial(context)
        let selection = inputs.judge
        let safe = allowSafeLane && SafeCommandLane.isSafe(command.rawValue)
        var reading = JudgeReading(
            outcome: result, verdict: nil, action: nil, note: safe ? "safe-lane" : nil
        )
        var floorsWouldBe = false
        if !safe, case .allow = result.decision {
            if selection.enabled, let bundle = selection.bundle {
                let run = judge.judge(JudgeCall(
                    command: command.rawValue, context: context,
                    engine: selection.engine, bundle: bundle,
                    onLateResult: lateLog.map { log in
                        lateResultLogger(
                            over: result, observing: true, provenance: provenance, guardMode: inputs.guardMode,
                            engine: selection.engine, contextPartial: partial, isPeek: isPeek, log: log)
                    }
                ))
                reading = read(run, over: result, provenance: provenance)
                if case .unavailable = run { floorsWouldBe = true }
            } else {
                floorsWouldBe = true
            }
        }
        return (reading, floorsWouldBe, partial)
    }

    /// What one judge run means for a pack-allow: the threshold-resolved
    /// action, the raised result, and the log note.
    struct JudgeReading {
        let outcome: EvaluationResult
        let verdict: LayaVerdict?
        let action: LayaVerdict.Action?
        let note: String?
        /// The thresholds `action` was resolved at, only when they came
        /// from the bundle (logged as the shadow-mode operating point).
        var operatingPoint: LayaThresholds? = nil
    }

    /// Verdict → provenance thresholds → truncation guard → raise. Shared by
    /// `apply` and `observe`; neither re-derives it.
    static func read(
        _ run: JudgeRun,
        over result: EvaluationResult,
        provenance: ActionProvenance
    ) -> JudgeReading {
        switch run {
        case .unavailable(let note):
            return JudgeReading(
                outcome: result, verdict: nil, action: nil, note: "judge-unavailable: \(note)"
            )
        case .failed, .warming, .busy, .late, .unreachable, .circuitOpen, .refused:
            let (raised, note) = failClosed(run, over: result)
            return JudgeReading(outcome: raised, verdict: nil, action: .review, note: note)
        case .verdict(let verdict):
            let t = thresholds(provenance: provenance, bundle: verdict.bundleThresholds)
            var action = verdict.action(blockThreshold: t.block, reviewThreshold: t.review)
            // Valid by construction: bundle review < block, and the min
            // with the fixed untrusted pair keeps review < block.
            let operatingPoint = verdict.bundleThresholds.flatMap { _ in
                try? LayaThresholds(block: t.block, review: t.review)
            }
            // The model never saw the truncated tail; an allow on a
            // partial view goes to a human instead of binding.
            let unseen = verdict.truncated && action == .allow
            if unseen { action = .review }
            return JudgeReading(
                outcome: action == .allow
                    ? result : raise(result, verdict: unseen ? nil : verdict, action: action, unavailable: truncatedReason),
                verdict: verdict, action: action, note: verdict.truncated ? "truncated" : nil,
                operatingPoint: operatingPoint
            )
        }
    }

    /// Logs a prediction that answered after its caller gave up (`late`),
    /// note `late-result`, so a judge outage shows its real latency in the
    /// judge log. The row describes what the caller got (`late` failed
    /// closed over `result`) and scores the late verdict with its own ms;
    /// a late run without a verdict names its outcome and run time in the
    /// note. Nothing here changes a verdict.
    static func lateResultLogger(
        over result: EvaluationResult,
        observing: Bool,
        provenance: ActionProvenance,
        guardMode: GuardMode,
        engine: JudgeEngine,
        contextPartial: Bool,
        isPeek: Bool,
        unread: Unread = .review,
        log: @escaping @Sendable (GatedEffect.JudgeLogRow) -> Void
    ) -> @Sendable (JudgeRun, Duration) -> Void {
        { run, ran in
            let ranUnread = unread == .runs && observing == false
            let returned = ranUnread ? notRead(result, run: .late) : failClosed(.late, over: result).result
            let reading = read(run, over: result, provenance: provenance)
            let note: String
            if reading.verdict != nil {
                note = "late-result"
            } else {
                let ms = Int64((Double(ran.components.seconds) + Double(ran.components.attoseconds) / 1e18) * 1000)
                note = "late-result: \(reading.note ?? "no verdict") after \(ms) ms"
            }
            var row = logRow(
                guardMode: guardMode, subject: observing || ranUnread ? .wouldBe(returned) : .live(returned),
                verdict: reading.verdict, action: reading.action, engine: engine,
                note: noteFor(note, contextPartial: contextPartial), now: Date(), isPeek: isPeek,
                operatingPoint: reading.operatingPoint
            )
            row.isLateResult = true
            log(row)
        }
    }

    /// Packs-only (no judge could score): an inline interpreter program the
    /// packs masked as data, carrying spawn/eval/delete/secret markers, is
    /// indeterminate rather than an unreviewed allow. (An unresolved
    /// package-script graph is floored earlier, by the door, judge or not.)
    static func packsOnlyFloor(_ result: EvaluationResult, command: ShellCommand) -> EvaluationResult {
        guard case .allow = result.decision else { return result }
        guard result.readings(of: command).contains(where: { InlineProgramGuard.requiresJudge($0) }) else { return result }
        var floored = EvaluationResult(
            outcome: .indeterminate(.inlineProgramNeedsJudge),
            matchingView: result.matchingView,
            analysis: result.analysis
        )
        // The lean list's scan reads them (`LeanStops.cantCheck`).
        floored.headReadings = result.headReadings
        return VerdictFloor.hold(result, floored)
    }

    /// A judge that cannot answer this request (prediction failed, still
    /// warming past the bounded wait, or busy) fails closed to human review.
    static func failClosed(
        _ run: JudgeRun, over result: EvaluationResult
    ) -> (result: EvaluationResult, note: String) {
        let note: String
        let reason: String
        switch run {
        case .warming:
            note = "judge-warming"
            reason = "Laya judge is still loading on this device; retry in a few seconds."
        case .busy:
            note = "judge-busy"
            reason = "Laya judge queue is full; retry shortly."
        case .late:
            note = "judge-late"
            reason = "rv degraded: judge late (no verdict in time); failing closed to review."
        case .circuitOpen(let retryIn):
            note = "judge-circuit-open"
            reason = "rv degraded: judge unavailable (circuit open, retrying in \(retrySeconds(retryIn))s); failing closed to review."
        case .unreachable:
            note = "judge-unreachable"
            reason = "Laya judge service (dev.rv.judge) is not reachable; failing closed. Run `rv doctor`."
        case .refused(let why):
            note = "judge-refused"
            reason = why
        case .failed, .unavailable, .verdict:
            note = "prediction-failed"
            reason = unavailableReason
        }
        return (raise(result, verdict: nil, action: .review, unavailable: reason), note)
    }

    /// User-visible reason when the judge could not score this request.
    static let unavailableReason = "Laya judge unavailable; failing closed. Run `rv doctor`."

    /// The model found nothing wrong in the part it could see.
    static let truncatedReason = "Laya judge: the command is too long, so the judge saw only part of it."

    /// RVServiceTests seam: the warming outcome over `result`.
    static func warmingOutcomeSeam(over result: EvaluationResult) -> (EvaluationResult, String) {
        let raised = failClosed(.warming, over: result)
        return (raised.result, raised.note)
    }

    /// The daemon's bound on waiting for an in-progress judge load, cut to
    /// the hook deadline less `JudgeAdmission.inferenceHeadroom` when one is
    /// bound. Past it the request goes to review (`judge-warming`); the load
    /// keeps going. Not part of `JudgeAdmission.waitBudget`, which bounds
    /// only the wait for the model slot after the load.
    public static let daemonLoadWait: Duration = .seconds(5)

    private static let loadWaitBox = Locked<Duration?>(nil)

    /// Current wait for an in-progress load; nil waits for completion (the
    /// short-lived CLI in-process path, which has no hook deadline to meet).
    static var loadWait: Duration? { loadWaitBox.withLock { $0 } }

    /// `rvd` binds `daemonLoadWait` at startup.
    public static func bindLoadWait(_ wait: Duration?) {
        loadWaitBox.withLock { $0 = wait }
    }

    /// Starts loading the judge this home would run, in the background, so
    /// the first judged request does not pay the model load. No-op when no
    /// bundle is installed or the platform has no CoreML. Cheap: resolves
    /// config and bundle paths, then hands the load to a utility queue.
    public static func prewarm(home: HomeDirectory?) {
        if let client = boundClient {
            warmPool(client, home: home)
            return
        }
        #if canImport(CoreML)
        guard let resolved = resolvedJudge(home: home, config: GuardConfig.read(home: home)) else { return }
        slot.prewarm(engine: resolved.engine, bundleDir: resolved.bundle)
        #endif
    }

    /// Judge block pins (boundReview .deny); review/abstain unlockable
    /// (Ask). `action` is the caller's threshold-resolved action — never
    /// re-derived here at default thresholds.
    static func raise(
        _ result: EvaluationResult,
        verdict: LayaVerdict?,
        action: LayaVerdict.Action,
        unavailable: String = unavailableReason
    ) -> EvaluationResult {
        let isBlock = action == .block
        let reason = verdict.map {
            "Laya judge: \($0.choice.rawValue) (risk \($0.risk.formatted(c: "%.2f")))"
        } ?? unavailable
        let deny = Deny(
            ruleID: (isBlock ? JudgeRule.block : JudgeRule.review).ruleID,
            reason: reason
        )
        return VerdictFloor.hold(result, EvaluationResult(
            outcome: .deny(deny, matched: nil),
            matchingView: result.matchingView,
            analysis: result.analysis,
            boundReview: isBlock ? .deny(deny) : nil
        ))
    }
}

/// One judge call: the command, its runtime context, and the engine and
/// bundle selected for this evaluation.
struct JudgeCall: Sendable {
    let command: String
    let context: JudgeContext
    let engine: JudgeEngine
    let bundle: URL
    /// Called, off the caller, when a prediction answers after the caller
    /// stopped waiting (`late`): its run and how long it ran. Logging only;
    /// the verdict already returned stands.
    var onLateResult: (@Sendable (JudgeRuntime.JudgeRun, Duration) -> Void)? = nil
}

/// The one judge call the gated door makes. Production runs the CoreML
/// judge; tests substitute a fixed reading to drive thresholds and
/// observe/enforce without a model.
protocol JudgePort: Sendable {
    func judge(_ call: JudgeCall) -> JudgeRuntime.JudgeRun
}

/// The judge pool when rvd bound one (`JudgeRuntime.bindClient`), with no
/// in-process fallback; otherwise the slot-cached CoreML judge (packs-only
/// on platforms without CoreML), which waits on an in-progress load for the
/// live `loadWait`.
struct LiveJudgePort: JudgePort {
    func judge(_ call: JudgeCall) -> JudgeRuntime.JudgeRun {
        if let client = JudgeRuntime.boundClient {
            // The same circuit as the in-process judge: a pool that keeps
            // timing out or is unreachable is skipped (review) without
            // spending each hook's budget on it.
            return JudgeRuntime.throughCircuit { JudgeRuntime.runPool(call, client: client) }
        }
        return JudgeRuntime.runJudge(
            command: call.command, context: call.context,
            engine: call.engine, bundle: call.bundle, wait: JudgeRuntime.loadWait,
            onLate: call.onLateResult ?? { _, _ in }
        )
    }
}

extension EvaluationResult {
    /// Observe posture: the door allows, keeping the view and analysis.
    /// Whole-guard: the same projection on every door.
    var observedAllow: EvaluationResult {
        EvaluationResult(outcome: .plain, matchingView: matchingView, analysis: analysis)
    }
}

/// The judge's load is still running past the caller's bounded wait.
enum JudgeLoadError: Error {
    case warming
}

#if canImport(CoreML)
/// One cached judge per engine: the stock three-question judge and the
/// fine-tuned single-pass judge load different bundles and must not share
/// a slot. Cache entries are keyed by bundle dir, so an upgraded bundle
/// is picked up; a load failure is cached only against the bundle's
/// model modification time, so repairing the bundle retries the load, and
/// for a minute at most, so a transient failure retries too.
/// Loads are single-flight (concurrent requests join one load) and run off
/// the caller, which waits at most `wait` (nil: until done).
final class JudgeSlot: Sendable {
    private let stock = SingleFlightLoader<LayaCoreMLJudge>()
    private let ft = SingleFlightLoader<FineTunedJudge>()
    private let coreML: @Sendable () -> CoreMLGuard

    init(coreML: @escaping @Sendable () -> CoreMLGuard = { JudgeRuntime.coreMLGuard }) {
        self.coreML = coreML
    }

    private static func stamp(_ bundleDir: URL) -> TimeInterval {
        let package = bundleDir.appendingPathComponent("model.mlpackage")
        let date = (try? FileManager.default.attributesOfItem(atPath: package.path))?[.modificationDate] as? Date
        return date?.timeIntervalSince1970 ?? 0
    }

    func stockJudge(bundleDir: URL, wait: Duration?) throws -> LayaCoreMLJudge {
        try Self.unwrap(stock.value(key: bundleDir, stamp: Self.stamp(bundleDir), wait: wait) {
            try LayaCoreMLJudge(bundleDir: bundleDir, coreML: self.coreML())
        })
    }

    func ftJudge(bundleDir: URL, wait: Duration?) throws -> FineTunedJudge {
        try Self.unwrap(ft.value(key: bundleDir, stamp: Self.stamp(bundleDir), wait: wait) {
            try FineTunedJudge(bundleDir: bundleDir, coreML: self.coreML())
        })
    }

    /// Starts the engine's load in the background; never blocks.
    func prewarm(engine: JudgeEngine, bundleDir: URL) {
        let stamp = Self.stamp(bundleDir)
        switch engine {
        case .laya:
            stock.prewarm(key: bundleDir, stamp: stamp) { try LayaCoreMLJudge(bundleDir: bundleDir, coreML: self.coreML()) }
        case .ft:
            ft.prewarm(key: bundleDir, stamp: stamp) { try FineTunedJudge(bundleDir: bundleDir, coreML: self.coreML()) }
        }
    }

    private static func unwrap<Judge>(_ outcome: SingleFlightLoader<Judge>.Outcome) throws -> Judge {
        switch outcome {
        case .ready(let judge): return judge
        case .failed(let error): throw error
        case .cachedFailure(let error): throw error
        case .warming: throw JudgeLoadError.warming
        }
    }
}
#else
/// Linux seam: no CoreML judge exists, every load is unavailable and
/// the gate runs packs-only. Referenced unconditionally above.
final class JudgeSlot: Sendable {}
#endif
