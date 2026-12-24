import Foundation
import RVDomain
import RVEngine
import RVFileStore
import RVHistory
import RVHooks
import RVPolicy
import RVUndo

/// Peek shows a matching grant without consuming it. Apply spends it.
public enum EvaluationIntent: Sendable, Equatable {
    case peek
    case apply
}

/// Policy-gate verb after the Evaluate session.
private enum PolicyVerb: Sendable {
    case peek
    case apply

    var recordsDenial: Bool {
        switch self {
        case .peek:
            false
        case .apply:
            true
        }
    }
}

/// A gated peek: what the door returns, and under observe the verdict
/// enforce would have returned (`rv test` / `rv explain` show that one).
package struct GatedVerdict: Sendable, Equatable {
    /// The would-be verdict and how enforce would have authorized it.
    package struct WouldBe: Sendable, Equatable {
        /// Through a Policy-gate preview, as enforce would show it.
        package let result: EvaluationResult
        /// Ask, pinned deny or allow: the projection the observed denial
        /// row's `would_be` is taken from.
        package let authorization: HookAuthorization

        package init(result: EvaluationResult, authorization: HookAuthorization) {
            self.result = result
            self.authorization = authorization
        }
    }

    /// What the door returns (under observe, the observed allow).
    package let result: EvaluationResult
    /// Which branch decided, under which configured guard mode.
    package let disposition: Disposition

    package init(result: EvaluationResult, disposition: Disposition = .enforced) {
        self.result = result
        self.disposition = disposition
    }

    /// Nil when the enforce branch decided (enforce mode, or a result the
    /// observe floor took) or no preview ran.
    package var wouldBe: WouldBe? { disposition.wouldBe }
    /// The guard mode the evaluation read (enforce when none was read).
    package var guardMode: GuardMode { disposition.guardMode }
    /// The observe floor stopped what enforce lets run (`FloorEffect.raised`).
    package var observeOnlyStop: Bool { disposition.observeOnlyStop }

    /// Observe was read, yet the enforce branch decided and did not allow:
    /// the observe floor (`ObserveFloor.rule`) stopped it, so it must never
    /// read like a would-be verdict. `stoppedInEveryMode` narrows it to a
    /// stop enforce makes too.
    package var stoppedInObserve: Bool {
        guardMode == .observe && wouldBe == nil && result.decision != .allow
    }

    /// Stopped under observe, and enforce stops it too.
    package var stoppedInEveryMode: Bool {
        stoppedInObserve && observeOnlyStop == false
    }

    /// The verdict to show: the would-be one under observe, else the result.
    package var shown: EvaluationResult { wouldBe?.result ?? result }

    /// Observe changed the outcome: enforce would have decided otherwise.
    package var observeOverrode: Bool {
        guard let wouldBe else { return false }
        return wouldBe.result.decision != result.decision
    }
}

/// Evaluates a command through the Evaluate session, then the Policy gate.
public struct GatedEvaluate: Sendable {
    public var corePacksReady: Bool { resolvedSession().corePacksReady }

    private enum Source: Sendable {
        case prepared(EvaluateSession)
        case deferred(
            build: @Sendable () -> EvaluateSession,
            slot: Locked<EvaluateSession?>
        )
    }

    private let source: Source
    let judge: any JudgePort

    /// Creates a door around an Evaluate session.
    public init(_ session: EvaluateSession = EvaluateSession()) {
        self.init(session, judge: LiveJudgePort())
    }

    /// Creates a door around an Evaluate session with an explicit judge.
    init(_ session: EvaluateSession, judge: any JudgePort) {
        self.source = .prepared(session)
        self.judge = judge
    }

    private init(source: Source, judge: any JudgePort) {
        self.source = source
        self.judge = judge
    }

    /// This door's session and rules with no judge (`SaferVetNoJudge`): a
    /// call that would reach the judge reads it as unavailable, so it never
    /// waits on a slot or a model load, never takes an admission slot from
    /// a real call, and never logs a late answer.
    package func withoutJudge() -> GatedEvaluate {
        GatedEvaluate(source: source, judge: SaferVetNoJudge())
    }

    /// Creates a door that defers session construction until first use, then reuses it.
    package init(lazySession: @escaping @Sendable () -> EvaluateSession) {
        self.source = .deferred(
            build: lazySession,
            slot: Locked(nil)
        )
        self.judge = LiveJudgePort()
    }

    private func resolvedSession() -> EvaluateSession {
        switch source {
        case .prepared(let session):
            return session
        case .deferred(let build, let slot):
            return slot.withLock { stored in
                if let stored {
                    return stored
                }
                let built = build()
                stored = built
                return built
            }
        }
    }

    /// Catalog-only file-tool door. Packs and Policy gate never see the path.
    public func runFile(
        _ action: FileToolAction,
        home: HomeDirectory? = nil,
        cwd: WorkingDirectory? = nil,
        host: LedgerHost = .tty,
        now: Date = Date()
    ) -> EvaluationResult {
        runFile(
            action, home: home, cwd: cwd, host: host, now: now,
            guardMode: JudgeRuntime.effectiveGuardMode(
                home: home, host: host,
                environment: ProcessInfo.processInfo.environment,
                config: GuardConfig.read(home: home)
            )
        )
    }

    /// File door with guard mode already read for this evaluation.
    func runFile(
        _ action: FileToolAction,
        home: HomeDirectory?,
        cwd: WorkingDirectory?,
        host: LedgerHost,
        now: Date,
        guardMode: GuardMode
    ) -> EvaluationResult {
        let decided = decideFile(action, home: home, cwd: cwd, host: host, now: now, guardMode: guardMode)
        Self.perform(decided.effects, home: home)
        return decided.result
    }

    /// File-door decision: the verdict plus the writes it asks for, in order.
    func decideFile(
        _ action: FileToolAction,
        home: HomeDirectory?,
        cwd: WorkingDirectory?,
        host: LedgerHost,
        now: Date,
        guardMode: GuardMode
    ) -> (result: EvaluationResult, effects: [GatedEffect]) {
        let workspace = Self.workspaceURL(cwd: cwd)
        let detailed = SecretAllowPaths.loadEffectiveDetailed(home: home, workspace: workspace)
        var effects: [GatedEffect] = []
        if let audit = Self.exemptionAudit(detailed.droppedRepoLiterals, workspace: workspace, now: now) {
            effects.append(audit)
        }
        let result = Self.fileRuling(
            action, allowPaths: detailed.effective,
            hostConfig: MCPHostConfigDoor.hostConfigGuard(home: home, managed: ManagedGate.state(home: home, now: now)),
            home: home, cwd: cwd)
        switch posture(result, door: .file(action), guardMode: guardMode, cwd: cwd, home: home, now: now, effects: &effects) {
        case .observed(let observed, let wouldBe, _):
            // `would_be` stays deny: the hook's file wire never asks
            // (`hookFileWire`).
            if let row = Self.denialRow(
                for: wouldBe, path: action.path.rawValue, host: host, tool: .file(action.kind), now: now,
                observed: true
            ) {
                effects.append(row)
            }
            return (observed, effects)
        case .enforced(let enforced, _):
            if let ran = Self.lettingFileRun(enforced, action: action, home: home, host: host, now: now, effects: effects) {
                return ran
            }
            // Checked on every enforced result, exactly as before effects
            // became values: past the deadline the check trips it, so
            // `HookDoor` swaps in the timeout deny even for an allow.
            guard HookDeadline.permitsSideEffects() else { return (enforced, effects) }
            // The agent's own search tool runs where the same `grep` does.
            let runs = enforced.decision == .indeterminate(.secretSearchUnfinished) && GuardConfig.read(home: home).stopList == .lean
            if let row = Self.denialRow(
                for: enforced, path: action.path.rawValue, host: host, tool: .file(action.kind), now: now, observed: runs, lean: runs
            ) {
                effects.append(row)
            }
            return (runs ? enforced.observedAllow : enforced, effects)
        }
    }

    /// Trampoline onto `peek(command:)` or `apply(command:)`.
    ///
    /// `allowlist` is invoked only on deny (T13: allow/indeterminate skip allowlist I/O).
    public func run(
        _ intent: EvaluationIntent,
        command: ShellCommand,
        cwd: WorkingDirectory?,
        home: HomeDirectory? = nil,
        grants: EphemeralAllowOnceTable,
        now: Date,
        allowlist: @escaping @Sendable () -> AllowlistSnapshot,
        host: LedgerHost = .tty,
        tool: LedgerTool = .bash
    ) async -> EvaluationResult {
        switch intent {
        case .peek:
            await peek(
                command: command,
                cwd: cwd,
                home: home,
                grants: grants,
                now: now,
                allowlist: allowlist,
                host: host,
                tool: tool
            )
        case .apply:
            await apply(
                command: command,
                cwd: cwd,
                home: home,
                grants: grants,
                now: now,
                allowlist: allowlist,
                host: host,
                tool: tool
            )
        }
    }

    /// Shows a matching grant without spending it. TTY `test` / `explain`.
    public func peek(
        command: ShellCommand,
        cwd: WorkingDirectory?,
        home: HomeDirectory? = nil,
        grants: EphemeralAllowOnceTable,
        now: Date,
        allowlist: @escaping @Sendable () -> AllowlistSnapshot,
        host: LedgerHost = .tty,
        tool: LedgerTool = .bash
    ) async -> EvaluationResult {
        await peek(
            Self.makeRequest(command: command, home: home),
            cwd: cwd,
            home: home,
            grants: grants,
            now: now,
            allowlist: allowlist,
            host: host,
            tool: tool
        )
    }

    /// `peek(command:)` plus, under observe, the verdict enforce would show.
    /// TTY `test` / `explain`. `adding`: packs that are off, answered as if
    /// they were on (`PackWeekCheck`).
    package func peekVerdict(
        command: ShellCommand,
        cwd: WorkingDirectory?,
        home: HomeDirectory? = nil,
        grants: EphemeralAllowOnceTable,
        now: Date,
        allowlist: @escaping @Sendable () -> AllowlistSnapshot,
        host: LedgerHost = .tty,
        tool: LedgerTool = .bash,
        adding packs: [PackID] = []
    ) async -> GatedVerdict {
        await gatedVerdict(
            .peek,
            Self.makeRequest(command: command, home: home, adding: packs),
            cwd: cwd,
            home: home,
            grants: grants,
            now: now,
            allowlist: allowlist,
            host: host,
            tool: tool,
            previewsWouldBe: true,
            inputs: Self.liveInputs(home: home, cwd: cwd, host: host)
        )
    }

    /// Spends a matching grant. Hook / `rvd` / in-process fallback.
    public func apply(
        command: ShellCommand,
        cwd: WorkingDirectory?,
        home: HomeDirectory? = nil,
        grants: EphemeralAllowOnceTable,
        now: Date,
        allowlist: @escaping @Sendable () -> AllowlistSnapshot,
        host: LedgerHost = .tty,
        tool: LedgerTool = .bash
    ) async -> EvaluationResult {
        await apply(
            Self.makeRequest(command: command, home: home),
            cwd: cwd,
            home: home,
            grants: grants,
            now: now,
            allowlist: allowlist,
            host: host,
            tool: tool
        )
    }

    /// Walk set for peek/apply and the XPC wire request. Nil home is day-one walk.
    public static func makeRequest(
        command: ShellCommand,
        home: HomeDirectory? = nil,
        adding packs: [PackID] = []
    ) -> EvaluationRequest {
        let walked = EvaluationWorld.walkedPackIDs(home: home).ids
        return EvaluationRequest(
            command: command,
            enabledPacks: walked + packs.filter { walked.contains($0) == false }
        )
    }

    /// Wire-path peek for an already-built request (ServiceRuntime explain/classify).
    /// CLI and in-process fallback must use `peek(command:)` so pack resolution stays shared.
    func peek(
        _ request: EvaluationRequest,
        cwd: WorkingDirectory?,
        home: HomeDirectory? = nil,
        grants: EphemeralAllowOnceTable,
        now: Date,
        allowlist: @escaping @Sendable () -> AllowlistSnapshot,
        host: LedgerHost = .tty,
        tool: LedgerTool = .bash
    ) async -> EvaluationResult {
        await gated(
            .peek,
            request,
            cwd: cwd,
            home: home,
            grants: grants,
            now: now,
            allowlist: allowlist,
            host: host,
            tool: tool,
            inputs: Self.liveInputs(home: home, cwd: cwd, host: host)
        )
    }

    /// Wire-path apply for an already-built request (ServiceRuntime evaluate).
    /// CLI and in-process fallback must use `apply(command:)` so pack resolution stays shared.
    func apply(
        _ request: EvaluationRequest,
        cwd: WorkingDirectory?,
        home: HomeDirectory? = nil,
        grants: EphemeralAllowOnceTable,
        now: Date,
        allowlist: @escaping @Sendable () -> AllowlistSnapshot,
        host: LedgerHost = .tty,
        tool: LedgerTool = .bash
    ) async -> EvaluationResult {
        await gated(
            .apply,
            request,
            cwd: cwd,
            home: home,
            grants: grants,
            now: now,
            allowlist: allowlist,
            host: host,
            tool: tool,
            inputs: Self.liveInputs(home: home, cwd: cwd, host: host)
        )
    }

    /// Wire-path `apply` plus, under observe, the verdict enforce would
    /// return (ServiceRuntime evaluate, for SDK callers).
    func applyVerdict(
        _ request: EvaluationRequest,
        cwd: WorkingDirectory?,
        home: HomeDirectory? = nil,
        grants: EphemeralAllowOnceTable,
        now: Date,
        allowlist: @escaping @Sendable () -> AllowlistSnapshot,
        host: LedgerHost = .tty,
        tool: LedgerTool = .bash
    ) async -> GatedVerdict {
        await gatedVerdict(
            .apply,
            request,
            cwd: cwd,
            home: home,
            grants: grants,
            now: now,
            allowlist: allowlist,
            host: host,
            tool: tool,
            previewsWouldBe: true,
            inputs: Self.liveInputs(home: home, cwd: cwd, host: host)
        )
    }

    /// The shell read: process env once, then config and stores once.
    static func liveInputs(
        home: HomeDirectory?, cwd: WorkingDirectory?, host: LedgerHost = .tty
    ) -> EvaluationInputs {
        EvaluationInputs.gather(
            home: home,
            cwd: cwd,
            environment: ProcessInfo.processInfo.environment,
            host: host
        )
    }

    /// Gated evaluate. `inputs` is gathered exactly once per evaluation,
    /// off the cooperative pool together with the evaluation, script check
    /// and judge (the shell doors pass a live gather; tests pass a value).
    func gated(
        _ intent: EvaluationIntent,
        _ request: EvaluationRequest,
        cwd: WorkingDirectory?,
        home: HomeDirectory?,
        grants: EphemeralAllowOnceTable,
        now: Date,
        allowlist: @escaping @Sendable () -> AllowlistSnapshot,
        host: LedgerHost,
        tool: LedgerTool,
        inputs: @autoclosure @escaping @Sendable () -> EvaluationInputs
    ) async -> EvaluationResult {
        await gatedVerdict(
            intent, request, cwd: cwd, home: home, grants: grants, now: now,
            allowlist: allowlist, host: host, tool: tool, previewsWouldBe: false, inputs: inputs()
        ).result
    }

    /// `gated` plus, under observe and when `previewsWouldBe`, the would-be
    /// verdict.
    func gatedVerdict(
        _ intent: EvaluationIntent,
        _ request: EvaluationRequest,
        cwd: WorkingDirectory?,
        home: HomeDirectory?,
        grants: EphemeralAllowOnceTable,
        now: Date,
        allowlist: @escaping @Sendable () -> AllowlistSnapshot,
        host: LedgerHost,
        tool: LedgerTool,
        previewsWouldBe: Bool,
        inputs: @autoclosure @escaping @Sendable () -> EvaluationInputs
    ) async -> GatedVerdict {
        let decided = await decideVerdict(
            intent, request, cwd: cwd, home: home, grants: grants, now: now,
            allowlist: allowlist, host: host, tool: tool, previewsWouldBe: previewsWouldBe, inputs: inputs()
        )
        // Exemption audit and judge log are file appends: keep them off the
        // cooperative pool, as they were when they ran inside the offload.
        // A quiet proof call drops only its own denial rows (read here, on
        // the request's task, where the gate is bound).
        let effects = HookProofGate.quieted(decided.effects, denied: HookProofGate.hides(decided.result))
        let overridesRecorded = await HookTiming.measure(.effects) {
            await JudgeOffload.run { Self.perform(effects, home: home) }
        }
        let result = overridesRecorded ? decided.result : Self.unrecordedOverride(decided.result, effects: effects)
        return GatedVerdict(result: result, disposition: decided.disposition)
    }

    /// Why an override whose `command.override` row was not written stays a deny.
    static let unrecordedOverrideReason =
        "rv could not write the audit log, so the override of this deny was not applied"

    /// The deny an override turns back into when its audit row did not land:
    /// no unrecorded allow ever leaves the gate.
    private static func unrecordedOverride(_ result: EvaluationResult, effects: [GatedEffect]) -> EvaluationResult {
        for effect in effects {
            guard case .overrideAudit(let row) = effect else { continue }
            return VerdictFloor.hold(result, EvaluationResult(
                outcome: .deny(Deny(ruleID: row.ruleID, reason: unrecordedOverrideReason), matched: nil),
                matchingView: result.matchingView, analysis: result.analysis
            ))
        }
        return result
    }

    /// Shell-door decision: the verdict plus the writes it asks for, in
    /// order. Grant spend / preview stays inline here (SEC-003). `inputs`
    /// is gathered once, inside the offload.
    func decide(
        _ intent: EvaluationIntent,
        _ request: EvaluationRequest,
        cwd: WorkingDirectory?,
        home: HomeDirectory?,
        grants: EphemeralAllowOnceTable,
        now: Date,
        allowlist: @escaping @Sendable () -> AllowlistSnapshot,
        host: LedgerHost,
        tool: LedgerTool,
        inputs: @autoclosure @escaping @Sendable () -> EvaluationInputs
    ) async -> (result: EvaluationResult, effects: [GatedEffect]) {
        let decided = await decideVerdict(
            intent, request, cwd: cwd, home: home, grants: grants, now: now,
            allowlist: allowlist, host: host, tool: tool, previewsWouldBe: false, inputs: inputs()
        )
        return (decided.result, decided.effects)
    }

    /// `decide` plus, under observe, the would-be verdict through a
    /// Policy-gate preview and its enforce authorization. Nil when the
    /// enforce branch decided, or when `previewsWouldBe` is false (the
    /// preview then runs only for an apply's observed denial row).
    func decideVerdict(
        _ intent: EvaluationIntent,
        _ request: EvaluationRequest,
        cwd: WorkingDirectory?,
        home: HomeDirectory?,
        grants: EphemeralAllowOnceTable,
        now: Date,
        allowlist: @escaping @Sendable () -> AllowlistSnapshot,
        host: LedgerHost,
        tool: LedgerTool,
        previewsWouldBe: Bool,
        inputs: @autoclosure @escaping @Sendable () -> EvaluationInputs
    ) async -> Decided {
        let verb: PolicyVerb
        switch intent {
        case .peek:
            verb = .peek
        case .apply:
            verb = .apply
        }
        let isPeek = verb == .peek
        // Order matters: the script check and the judge run BEFORE the
        // Policy gate, and the gate then sees the final deny exactly
        // once. A judge/script Ask can therefore redeem the grant its
        // approval plants (no infinite Ask loop), and an allow-once
        // grant for a pack deny is never spent on a result the judge
        // would have re-denied afterwards.
        // The input reads, evaluation and judge steps block (file reads,
        // model load wait, inference): run them off the cooperative pool.
        // (The hook-local evaluator gathers `inputs` before calling, on its
        // own thread, to record the guard mode it read; it makes one call
        // per process, so nothing else waits on that thread.)
        // The Policy gate and every `HookDeadline` check stay here, where
        // the task-local deadline is bound.
        // The effects the offloaded steps ask for (exemption audit, judge
        // log) come back out of the closure, in order, with the result;
        // the denial row is appended after the Policy gate, here.
        // Past the hook's deadline nothing more runs: indeterminate (`HookCutoff`).
        guard HookDeadline.permitsSideEffects() else {
            return Decided(result: HookCutoff.result, effects: [], disposition: .enforced)
        }
        // Doctor's proof call stays guarding under `rv observe on` (bound here).
        let proofCall = HookProofGate.quiet
        let (screened, safety, guardMode, offloaded, observesAll, copies) = await JudgeOffload.run { [self] in
            let gathered = HookTiming.measure(.inputs) { inputs() }
            var written = request.literalsResolved(home)
            if case .hook(let agent) = host {
                written.agentTypesIntoPrograms = agent.typesIntoPrograms
                written.runsInClaudeShell = agent == .claude
            }
            var effects: [GatedEffect] = []
            let result = HookCutoff.passed ? HookCutoff.result : HookTiming.measure(.policy) {
                evaluateWithSemantics(written, cwd: cwd, home: home, store: gathered.store, now: now, effects: &effects)
            }
            let screened = HookCutoff.passed ? Posture.enforced(HookCutoff.result) : HookTiming.measure(.screen) {
                posture(
                    result,
                    door: .shell(written, inputs: gathered, isPeek: isPeek),
                    guardMode: gathered.guardMode,
                    cwd: cwd,
                    home: home,
                    now: now, host: host,
                    effects: &effects
                )
            }
            let copies = CommandCopies(
                written.command, sentAs: request.command, cwd: cwd, home: home, host: host, isPeek: isPeek || proofCall)
            return (screened, gathered.store.safety, gathered.guardMode, effects, gathered.observesAll, copies)
        }
        var effects = offloaded
        let candidate: EvaluationResult
        var floor = FloorEffect.none
        switch screened {
        case .observed(let observed, let unfloored, let basis):
            // The would-be verdict through a Policy-gate preview (an
            // allowlist entry or live grant would have let it through;
            // nothing is spent): on apply, what enforcement would have
            // denied; for a verdict caller, what enforce would show. Other
            // peeks skip it. Not deadline-gated: the reply is an allow
            // either way, and checking would trip the deadline into a
            // timeout deny.
            var recordsDenial = false
            if verb.recordsDenial, case .deny = unfloored.decision { recordsDenial = true }
            // The packs-only floor turns an unscored allow (no bundle, or a
            // judge that is unavailable) indeterminate, as enforce does. Apply
            // always records what enforce would refuse, so it floors here; a
            // peek floors only below, where the would-be is consumed, so a
            // plain peek never parses the inline program.
            let floored = verb.recordsDenial && basis == .packsOnly
                ? JudgeRuntime.packsOnlyFloor(unfloored, command: request.command)
                : unfloored
            // What runs keeps a copy first of what it deletes or writes over.
            effects += copies?.effects(running: floored, isLean: guardMode == .enforce) ?? []
            if verb.recordsDenial, case .indeterminate = floored.decision, let row = Self.denialRow(
                for: floored, path: nil, host: host, tool: tool, now: now, observed: true,
                wouldBe: Self.ledgerWouldBe(HookAuthorization.project(result: floored, cwd: cwd)),
                lean: guardMode == .enforce
            ) {
                // An unfinished evaluation enforcement would refuse. It never
                // reaches the Policy gate as a ledger row, not even a preview.
                effects.append(row)
            }
            guard recordsDenial || previewsWouldBe else {
                let disposition = Disposition.observeBranch(configured: guardMode, wouldBe: nil)
                return Decided(result: observed, effects: effects, disposition: disposition)
            }
            let wouldBe = basis == .packsOnly && !verb.recordsDenial
                ? JudgeRuntime.packsOnlyFloor(unfloored, command: request.command)
                : floored
            let previewed = holdingTheRest(
                await Self.policyFinish(
                    .peek, candidate: wouldBe, request: request, cwd: cwd, grants: grants,
                    now: now, allowlist: allowlist, safety: safety),
                candidate: wouldBe, request: request, cwd: cwd, home: home, now: now, allowlist: allowlist, inputs: { inputs() })
            let authorization = HookAuthorization.project(result: previewed.result, cwd: cwd)
            if recordsDenial, let row = Self.denialRow(
                for: previewed.result, path: nil, host: host, tool: tool, now: now, observed: true,
                wouldBe: Self.ledgerWouldBe(authorization), lean: guardMode == .enforce
            ) {
                effects.append(row)
            }
            let previewedWouldBe = GatedVerdict.WouldBe(result: previewed.result, authorization: authorization)
            return Decided(
                result: observed, effects: effects,
                disposition: .observeBranch(configured: guardMode, wouldBe: previewedWouldBe))
        case .enforced(let enforced, let raised):
            candidate = enforced
            floor = raised
        }
        let decision = await HookTiming.measure(.gate) {
            holdingTheRest(
                await Self.policyFinish(
                    verb, candidate: candidate, request: request, cwd: cwd, grants: grants,
                    now: now, allowlist: allowlist, safety: safety),
                candidate: candidate, request: request, cwd: cwd, home: home, now: now, allowlist: allowlist, inputs: { inputs() })
        }
        // The rebase exception runs only once what it throws away is kept.
        let isRecovery = verb == .apply && decision.override == .rebaseRecovery
        let hasWayBack = isRecovery ? await JudgeOffload.run { copies?.keepWholly(for: candidate, home: home) == true } : true
        let finished = hasWayBack ? decision.result : candidate
        let override = hasWayBack ? decision.override : .none
        // An ask-tier stop on an agent with no prompt runs, but only once
        // rv has kept the way back; it is logged as "would ask". With no
        // way back (a remote delete, a copy that hit a limit) it stops.
        if verb == .apply, override == .none,
           let ran = Self.askRanWithWayBack(
               finished, request: request, cwd: cwd, home: home, host: host, tool: tool, now: now)
        {
            effects += ran.rows + (copies?.effects(for: finished, reason: .asked, kept: .gitWork) ?? [])
            return Decided(
                result: ran.result, effects: effects,
                disposition: .enforceBranch(configured: guardMode, floor: .none, finished: ran.result))
        }
        if finished.decision == .allow, isRecovery == false {
            let isUnlocked = override == .allowOnce || override == .allowlist
            effects += copies?.effects(for: candidate, reason: isUnlocked ? .unlocked : .allowed) ?? []
        }
        // On the task, after the offload (`HookDeadline.current` is
        // task-local). Checked on every apply, allow included: past the
        // deadline the check trips it and `HookDoor` swaps in the timeout
        // deny, so no denial row is emitted for a reply nobody reads.
        let denialInTime = verb.recordsDenial && HookDeadline.permitsSideEffects()
        if denialInTime, let row = Self.denialRow(for: finished, path: nil, host: host, tool: tool, now: now) {
            effects.append(row)
        }
        // An allow-once grant spent in time keeps its reply even when the
        // deadline passes after (`HookDoor` sends no timeout deny then), so
        // the deny that reply becomes, if the override row fails, keeps its
        // rows too.
        if verb.recordsDenial,
           let row = Self.overrideAudit(candidate: candidate, finished: finished, override: override,
                                        host: host, tool: tool, cwd: cwd, now: now,
                                        withDenial: denialInTime || override == .allowOnce) {
            effects.append(row)
        }
        return Self.lettingRun(Decided(
            result: finished, effects: effects,
            disposition: .enforceBranch(configured: guardMode, floor: floor, finished: finished)),
            observesAll: observesAll && verb == .apply && proofCall == false, copies: copies,
            cwd: cwd, host: host, tool: tool, now: now)
    }

    /// The run of an ask-tier stop (`AskTier.ask`) on an agent with no
    /// prompt (`AgentPromptContext.none`): the way back (`UndoPlan`) is kept
    /// now, and only a whole copy lets it run, as an allow with an
    /// observed "would ask" row. Nil: it stops as before.
    private static func askRanWithWayBack(
        _ finished: EvaluationResult, request: EvaluationRequest, cwd: WorkingDirectory?, home: HomeDirectory?,
        host: LedgerHost, tool: LedgerTool, now: Date
    ) -> (result: EvaluationResult, rows: [GatedEffect])? {
        guard AgentPromptContext.current == AgentPrompt.none, case .deny = finished.decision,
              HookAuthorization.project(result: finished, cwd: cwd) == .ask, AskTier.of(finished) == .ask,
              HookDeadline.permitsSideEffects(), let home,
              let keep = UndoHookPoint.request(for: finished, command: request.command, cwd: cwd, host: host),
              UndoHookPoint.keepsTheRightRepository(keep, command: request.command),
              UndoHookPoint.keepWholly([keep], home: home)
        else { return nil }
        let row = denialRow(
            for: finished, path: nil, host: host, tool: tool, now: now, observed: true, wouldBe: .ask)
        return (finished.observedAllow, row.map { [$0] } ?? [])
    }

    /// The Policy gate over a candidate verdict. Fast path: allow and
    /// indeterminate never touch PolicyGate or the allowlist loader;
    /// PolicyGate returns them unchanged anyway.
    private static func policyFinish(
        _ verb: PolicyVerb,
        candidate: EvaluationResult,
        request: EvaluationRequest,
        cwd: WorkingDirectory?,
        grants: EphemeralAllowOnceTable,
        now: Date,
        allowlist: @escaping @Sendable () -> AllowlistSnapshot,
        safety: SafetyLevel
    ) async -> (result: EvaluationResult, override: PolicyOverride) {
        switch candidate.decision {
        case .allow, .indeterminate:
            return (candidate, .none)
        case .deny:
            if HookAuthorization.policyGateAccess(for: candidate) == .skip {
                return (candidate, .none)
            }
            if verb == .apply, HookDeadline.permitsSideEffects() == false {
                // The hook client already gave up: spending the human's
                // allow-once grant on a reply nobody reads would burn it.
                return (candidate, .none)
            }
            let snapshot = allowlist()
            let rebasing = GitRebaseProbe.rebaseInProgress(cwd: cwd)
            let decision = await applyPolicy(
                verb,
                result: candidate,
                cwd: cwd,
                snapshot: snapshot,
                grants: grants,
                now: now,
                rebaseInProgress: rebasing,
                safety: safety,
                maskedSegments: Normalize.maskedSegments(of: request.command),
                invocationPrefix: Normalize.invocationPrefix(of: request.command)
            )
            return (decision.result, decision.override)
        }
    }

    /// Which door is asking. Shell doors run the script check and judge.
    enum Door {
        case file(FileToolAction)
        case shell(EvaluationRequest, inputs: EvaluationInputs, isPeek: Bool)

        /// The door for what `rv run` starts, as the verdict read it
        /// (`droppingRVRun`): every later check reads the same text.
        var lookingThroughRVRun: Door {
            guard case .shell(var request, let inputs, let isPeek) = self,
                  let started = ShellPipeline.droppingRVRun(request.command.rawValue)
            else { return self }
            request.command = ShellCommand(rawValue: started)
            return .shell(request, inputs: inputs, isPeek: isPeek)
        }

        var observeFloor: ObserveFloor.Door {
            switch self {
            case .file(let action): .file(action)
            case .shell(let request, let inputs, _): .shell(request.command, store: inputs.store)
            }
        }
    }

    /// `observed` is final: the door returns it as-is; `wouldBe` is what
    /// enforcement would have acted on (observed denial row), before the
    /// packs-only floor when `basis` is `.packsOnly`. `enforced` is what the door
    /// acts on (Policy gate, denial row).
    enum Posture {
        case observed(EvaluationResult, wouldBe: EvaluationResult, basis: WouldBeBasis)
        /// `floor` `.raised`: the observe floor stopped what enforce would let
        /// run (stopping rvd, writing rv's install: enforce fails closed
        /// without rvd instead), so the stop is observe's alone.
        case enforced(EvaluationResult, floor: FloorEffect = .none)
    }

    /// The one observe/enforce branch, shared by every door.
    ///
    /// Observe is whole-guard: everything is evaluated, the would-be verdict
    /// is logged (shell doors, as a `.judgeLog` effect), and the door allows. Grants are never spent
    /// on that path; apply and the file door record a would-be deny as an
    /// observed denial row. Enforce runs the script
    /// check, then the judge, over a pack-allow; anything else is returned
    /// untouched (a pack deny is a floor neither may lower).
    ///
    /// Observe never relaxes rv's own protection (`ObserveFloor.rule`):
    /// such a result takes the enforce branch, on every door, with the
    /// result the floor hands back. Stopping rvd, writing its install, or
    /// touching rv's protection only in program text the command feeds a
    /// shell is floored at "run it in Terminal" there (an allow becomes
    /// indeterminate; a deny stays the deny). Otherwise a shell command
    /// running a program rv cannot see is sent to Terminal
    /// (`observe.floor:unanalyzable`) whatever its verdict, since observe
    /// would have let it run.
    /// The observe floor's reader for one segment of a shell command: the
    /// same pack and semantic evaluation as the whole command, with its
    /// audit rows dropped (the whole command's verdict records them).
    func segmentVerdict(
        _ door: Door, cwd: WorkingDirectory?, home: HomeDirectory?, now: Date
    ) -> ((ShellCommand) -> EvaluationResult)? {
        guard case .shell(let request, let inputs, _) = door else { return nil }
        return { segment in
            if HookCutoff.passed { return HookCutoff.result }
            var inner = request
            inner.command = segment
            var dropped: [GatedEffect] = []
            return self.evaluateWithSemantics(
                inner, cwd: cwd, home: home, store: inputs.store, now: now, effects: &dropped
            )
        }
    }

    private func posture(
        _ evaluated: EvaluationResult,
        door: Door,
        guardMode: GuardMode,
        cwd: WorkingDirectory?,
        home: HomeDirectory?,
        now: Date, host: LedgerHost = .tty,
        effects: inout [GatedEffect]
    ) -> Posture {
        let door = door.lookingThroughRVRun
        var result = evaluated
        var mode = guardMode
        var floor = FloorEffect.none
        if guardMode == .observe,
           case .enforce(let floored) = ObserveFloor.rule(
               evaluated, door: door.observeFloor,
               context: ObserveFloor.Context(home: home, cwd: cwd, now: now, segmentVerdict: segmentVerdict(door, cwd: cwd, home: home, now: now))
           )
        {
            result = floored
            mode = .enforce
            floor = evaluated.decision == .allow && floored.decision != .allow ? .raised : .none
        }
        // An ask-tier deny speaks for the whole command only when no other
        // part of it stops: `git branch -D tmp && git reset --hard` is the
        // reset's stop, never a prompt about the branch. Watch mode's
        // would-be is the same stop.
        if case .shell(let request, let inputs, _) = door, let stop = stopTierSegment(
            result, request: request, inputs: inputs, cwd: cwd, home: home, now: now)
        {
            if mode == .enforce { return .enforced(stop, floor: floor) }
            result = stop
        }
        guard case .shell(let request, let inputs, let isPeek) = door else {
            // A file door routes to a file tier only; anything but `fileObserve` reads as enforce.
            let route = PostureRoute.of(
                configured: guardMode, effective: mode, door: .file, judgeEnabled: false, judgeShadow: false, stops: .full)
            guard route == .fileObserve else { return .enforced(result, floor: floor) }
            return .observed(result.observedAllow, wouldBe: result, basis: .judged)
        }
        let route = PostureRoute.of(configured: guardMode, effective: mode, door: .shell,
            judgeEnabled: inputs.judge.enabled, judgeShadow: inputs.judge.shadow, stops: inputs.stops)
        switch route {
        case .shellObservePacksOnly:
            // Judge opted out: the would-be is enforce's packs-only answer; nothing reaches the judge log.
            let screened = scriptScreen(
                result, request: request, cwd: cwd, home: home, inputs: inputs, now: now, effects: &effects)
            return .observed(screened.result.observedAllow, wouldBe: screened.result, basis: .packsOnly)
        case .shellObserveShadow:
            // Shadow judge: the would-be is the packs-only answer enforce gives (`.packsOnly`, as
            // `JudgeRuntime.apply` returns under shadow), so `rv blocks` never shows a judge stop
            // enforce would not make; the judge's opinion only reaches the judge log.
            let screened = scriptScreen(
                result, request: request, cwd: cwd, home: home, inputs: inputs, now: now, effects: &effects)
            let log = JudgeRuntime.shadow(
                screened.result, command: request.command,
                inputs: inputs, judge: judge, provenance: request.provenance, now: now,
                cwd: cwd, allowSafeLane: screened.allowSafeLane, isPeek: isPeek,
                lateLog: Self.lateJudgeLog(home: home))
            effects.append(.judgeLog(log))
            return .observed(screened.result.observedAllow, wouldBe: screened.result, basis: .packsOnly)
        case .shellObserveJudge:
            let screened = scriptScreen(
                result, request: request, cwd: cwd, home: home, inputs: inputs, now: now, effects: &effects)
            let observed = JudgeRuntime.observe(
                wouldBe: screened.result, command: request.command,
                inputs: inputs, judge: judge, provenance: request.provenance, now: now,
                cwd: cwd, allowSafeLane: screened.allowSafeLane, isPeek: isPeek,
                lateLog: Self.lateJudgeLog(home: home))
            effects.append(.judgeLog(observed.log))
            let basis: WouldBeBasis = observed.floorsWouldBe ? .packsOnly : .judged
            return .observed(observed.result, wouldBe: observed.wouldBe, basis: basis)
        case .shellLeanCandidate:
            // The host's stop list (the default): only it stops; the rest runs and is logged.
            return leanPosture(
                result, request: request, inputs: inputs, cwd: cwd, home: home, now: now, isPeek: isPeek, host: host,
                effects: &effects)
        case .shellEnforce, .fileObserve, .fileEnforce:
            // `guard.stops: full`, or a file tier, which a shell door never gets.
            let screened = scriptScreen(
                result, request: request, cwd: cwd, home: home, inputs: inputs, now: now, effects: &effects)
            if screened.scriptDenied {
                return .enforced(screened.result, floor: floor)
            }
            let judged = JudgeRuntime.apply(
                to: screened.result, command: request.command,
                inputs: inputs, judge: judge, provenance: request.provenance, now: now,
                cwd: cwd, allowSafeLane: screened.allowSafeLane, isPeek: isPeek,
                lateLog: Self.lateJudgeLog(home: home))
            if let log = judged.log {
                effects.append(.judgeLog(log))
            }
            return .enforced(judged.result, floor: floor)
        }
    }

    /// The first part of `result`'s command that stops on its own, when
    /// `result` is an ask-tier deny (`AskTier.ask`) of a command made of
    /// several parts (chained segments, launched commands, shell payloads,
    /// each read by `segmentVerdict`). A part counts when it allows, is ask
    /// tier too, or is off the host's stop list. Nil: the ask stands.
    private func stopTierSegment(
        _ result: EvaluationResult, request: EvaluationRequest, inputs: EvaluationInputs,
        cwd: WorkingDirectory?, home: HomeDirectory?, now: Date
    ) -> EvaluationResult? {
        guard case .deny = result.decision, AskTier.of(result) == .ask,
              let read = segmentVerdict(.shell(request, inputs: inputs, isPeek: false), cwd: cwd, home: home, now: now)
        else { return nil }
        guard let segments = ObserveFloor.catastropheSegments(request.command, inTime: { HookCutoff.passed == false })
        else { return HookCutoff.result }
        let lean = HostStopList.Reader(
            cwd: cwd, home: home, segmentVerdict: read, command: request.command.rawValue,
            typesIntoPrograms: request.agentTypesIntoPrograms)
        for segment in segments where segment != request.command.rawValue {
            if HookCutoff.passed { return HookCutoff.result }
            let verdict = read(ShellCommand(rawValue: segment))
            if case .allow = verdict.decision { continue }
            if case .deny = verdict.decision, AskTier.of(verdict) == .ask { continue }
            // On the host's stop list only its own stops count.
            if inputs.stops == .lean, HostStopList.stops(verdict, part: segment, reader: lean) == false { continue }
            return verdict
        }
        return nil
    }

    /// Where a prediction that answered after its caller gave up is logged:
    /// straight to the judge log, since the request's effects are long
    /// performed by then. nil without a home (nothing to log to).
    static func lateJudgeLog(home: HomeDirectory?) -> (@Sendable (GatedEffect.JudgeLogRow) -> Void)? {
        guard let home else { return nil }
        return { @Sendable row in JudgeRuntime.appendLog(row, home: home) }
    }

    /// Package-script check over a pack-allow. A script deny is projected
    /// over the pack result; an unresolved graph is indeterminate before
    /// any judge runs. `scriptDenied` means the screen's result is final.
    struct ScriptScreen {
        let result: EvaluationResult
        let allowSafeLane: Bool
        let scriptDenied: Bool
    }

    func scriptScreen(
        _ result: EvaluationResult,
        request: EvaluationRequest,
        cwd: WorkingDirectory?,
        home: HomeDirectory?,
        inputs: EvaluationInputs,
        now: Date,
        effects: inout [GatedEffect]
    ) -> ScriptScreen {
        guard case .allow = result.decision else {
            return ScriptScreen(result: result, allowSafeLane: true, scriptDenied: false)
        }
        let readings = result.readings(of: request.command)
        switch scriptVerdict(
            readings, for: request, cwd: cwd, home: home, inputs: inputs, now: now, effects: &effects) {
        case .deny(let hit):
            return ScriptScreen(
                result: Self.projectScriptHit(hit, over: result), allowSafeLane: true, scriptDenied: true
            )
        case .unresolved:
            // Nobody has read what this runner executes. The judge only
            // ever sees the top-level string (`npm test`), so it cannot
            // vouch for the graph either: a human decides, judge or not.
            // Depth, cycle and evaluation caps all land here.
            return ScriptScreen(
                result: EvaluationResult(
                    outcome: .indeterminate(.packageScriptUnresolved),
                    matchingView: result.matchingView,
                    analysis: result.analysis
                ),
                allowSafeLane: false, scriptDenied: true
            )
        case .needsJudge:
            // A package bin, a remote runner, or a run after earlier work
            // with no script to run: no body the judge cannot see, so the
            // judge decides from the whole command, never the safe lane.
            return ScriptScreen(result: result, allowSafeLane: false, scriptDenied: false)
        case .clear(let allBodiesSafe):
            // A body that is not itself safe-lane (`jest`, `node x.js`)
            // keeps the command in front of the judge.
            return ScriptScreen(result: result, allowSafeLane: allBodiesSafe, scriptDenied: false)
        }
    }

    private static func projectScriptHit(
        _ hit: EvaluationResult, over base: EvaluationResult
    ) -> EvaluationResult {
        VerdictFloor.hold(base, EvaluationResult(
            outcome: hit.outcome,
            matchingView: base.matchingView,
            analysis: base.analysis,
            boundReview: hit.boundReview
        ))
    }

    /// Script bodies in the request's workspace reuse the gathered store;
    /// a body in another package directory reads that directory's store.
    /// Each body's effects append in body evaluation order.
    private func scriptVerdict(
        _ commands: [ShellCommand],
        for request: EvaluationRequest,
        cwd: WorkingDirectory?,
        home: HomeDirectory?,
        inputs: EvaluationInputs,
        now: Date,
        effects: inout [GatedEffect]
    ) -> PackageScriptGate.Verdict {
        PackageScriptGate.evaluate(commands, cwd: cwd, home: home) { body, packageCwd in
            if HookCutoff.passed { return HookCutoff.result }
            let bodyRequest = EvaluationRequest(
                command: body,
                enabledPacks: request.enabledPacks,
                budget: request.budget,
                provenance: request.provenance,
                agentTypesIntoPrograms: request.agentTypesIntoPrograms
            )
            let store = packageCwd == cwd
                ? inputs.store
                : PolicyStoreInputs.gather(home: home, cwd: packageCwd)
            return evaluateWithSemantics(
                bodyRequest, cwd: packageCwd, home: home, store: store, now: now, effects: &effects
            )
        }
    }

    private static func applyPolicy(
        _ verb: PolicyVerb,
        result: EvaluationResult,
        cwd: WorkingDirectory?,
        snapshot: AllowlistSnapshot,
        grants: EphemeralAllowOnceTable,
        now: Date,
        rebaseInProgress: Bool,
        safety: SafetyLevel,
        maskedSegments: [String]?,
        invocationPrefix: [String]
    ) async -> PolicyDecision {
        switch verb {
        case .peek:
            return await PolicyGate.preview(
                for: result,
                cwd: cwd,
                allowlist: snapshot,
                grants: grants,
                now: now,
                rebaseInProgress: rebaseInProgress,
                safety: safety,
                maskedSegments: maskedSegments,
                invocationPrefix: invocationPrefix
            )
        case .apply:
            // The claim runs inside the grant table, atomically with the
            // spend: past the deadline the grant stays live for the retry,
            // and a grant spent in time keeps its allow even if the
            // deadline passes during the remaining steps.
            let deadline = HookDeadline.current
            return await PolicyGate.consumingGrant(
                for: result,
                cwd: cwd,
                allowlist: snapshot,
                grants: grants,
                now: now,
                rebaseInProgress: rebaseInProgress,
                safety: safety,
                maskedSegments: maskedSegments,
                invocationPrefix: invocationPrefix,
                claim: { deadline?.claimGrantSpend() ?? true }
            )
        }
    }

    /// Policy-store I/O (safety, secret allow-paths, typed rules) around the
    /// Engine evaluation door. The door owns evaluate → unwrap → probe →
    /// analyze → apply; the Policy gate runs after, in `gated`.
    /// Phase 2A has no principal-bound human grant transaction. Evaluate the
    /// canonical packs and hard policy without reading or consuming owner grants.
    /// A denied action stays denied until that separate authority flow exists.
    /// The script check and judge DO apply here — the guard is whole, on
    /// every door; only grant redemption is absent.
    func evaluateAgent(
        _ request: EvaluationRequest,
        cwd: WorkingDirectory?,
        home: HomeDirectory?,
        now: Date = Date()
    ) -> EvaluationResult {
        evaluateAgent(
            request, cwd: cwd, home: home, now: now,
            inputs: Self.liveInputs(home: home, cwd: cwd)
        )
    }

    /// Agent door with inputs already gathered for this evaluation.
    func evaluateAgent(
        _ request: EvaluationRequest,
        cwd: WorkingDirectory?,
        home: HomeDirectory?,
        now: Date,
        inputs: EvaluationInputs
    ) -> EvaluationResult {
        let decided = decideAgent(request, cwd: cwd, home: home, now: now, inputs: inputs)
        Self.perform(decided.effects, home: home)
        return decided.result
    }

    /// Agent-door decision: the verdict plus the writes it asks for, in
    /// order. The agent door never records a denial row.
    func decideAgent(
        _ request: EvaluationRequest,
        cwd: WorkingDirectory?,
        home: HomeDirectory?,
        now: Date,
        inputs: EvaluationInputs
    ) -> (result: EvaluationResult, effects: [GatedEffect]) {
        var effects: [GatedEffect] = []
        let result = evaluateWithSemantics(
            request, cwd: cwd, home: home, store: inputs.store, now: now, effects: &effects
        )
        switch posture(
            result,
            door: .shell(request, inputs: inputs, isPeek: false),
            guardMode: inputs.guardMode,
            cwd: cwd,
            home: home,
            now: now,
            effects: &effects
        ) {
        case .observed(let final, _, _), .enforced(let final, _):
            return (final, effects)
        }
    }

    private func evaluateWithSemantics(
        _ request: EvaluationRequest,
        cwd: WorkingDirectory?,
        home: HomeDirectory?,
        store: PolicyStoreInputs,
        now: Date,
        effects: inout [GatedEffect]
    ) -> EvaluationResult {
        let workspace = Self.workspaceURL(cwd: cwd)
        // Peek audits the same as apply: the row describes repo policy
        // state observed at evaluation, not the decision.
        if let audit = Self.exemptionAudit(
            store.allowPaths.droppedRepoLiterals, workspace: workspace, now: now
        ) {
            effects.append(audit)
        }
        guard let policy = store.policy else {
            return EvaluationResult(
                outcome: .deny(
                    Deny(
                        ruleID: BuiltinRule.typedRulesInvalid.ruleID,
                        reason: "Typed rules could not be loaded."
                    ),
                    matched: nil
                ),
                matchingView: Normalize.matchingView(of: request.command)
            )
        }
        let secretPaths = SecretPathDecider(
            safety: store.safety,
            allowPaths: store.allowPaths.effective,
            home: home
        )
        // One memo for both passes: they differ only in how secret-path candidates
        // resolve. A recent identical call's derivations seed it (`EvaluationMemoCache`).
        let session = resolvedSession()
        var memo = EvaluationMemoCache.checkOut(request, cwd: cwd, packs: session.memoVersion)
        defer { EvaluationMemoCache.checkIn(memo, request, cwd: cwd, packs: session.memoVersion) }
        func run(_ request: EvaluationRequest, _ secretPaths: SecretPathDecider, _ memo: inout EvaluationMemo) -> EvaluationResult {
            session.evaluateWithSemantics(
                request,
                secretPaths: secretPaths,
                workingDirectory: cwd,
                gitProbe: { unwrapped in
                    GitLiveProbe.world(unwrapped: unwrapped, fallbackCwd: cwd)
                },
                filesystemProbe: { unwrapped in
                    attachingMCPHostConfigGuard(
                        store.mcpHostConfigGuard,
                        to: FilesystemLiveProbe.context(
                            unwrapped: unwrapped,
                            command: request.command,
                            cwd: cwd,
                            homeDirectory: home
                        ),
                        homeDirectory: home
                    )
                },
                policy: policy,
                // The hook client's deadline (bound by `JudgeOffload`): an
                // evaluation it has given up on stops pattern search. Not
                // the judge deadline: a non-hook door's judge bound must not
                // turn its rule verdict indeterminate.
                patternBudget: PatternBudget(hardDeadline: JudgeOffload.hookDeadline),
                judgesHiddenCommands: false,
                memo: &memo
            )
        }
        func written(_ request: EvaluationRequest) -> EvaluationResult {
            // First pass without resolution: packs and semantics own their
            // denials with the rich analysis they attach. Only when that pass
            // would allow does the alias-resolution seam run, escalating allows
            // whose candidates really land on secret paths (F-2: symlinks
            // disarming path rules must not buy an allow).
            let stance = run(request, secretPaths, &memo)
            let resolved = secretPaths.escalatesToAliasPass(stance)
                ? run(request, secretPaths.withResolution(SecretPathCandidateResolver.resolution(home: home, cwd: cwd)), &memo)
                : stance
            // `git commit --no-verify` or moving core.hooksPath skips rv's
            // commit check, but only in a repository that has it.
            let scanned = SecretsScanHookProbe.tighten(resolved, command: request.command, cwd: cwd, home: home)
            let nested = NestedAgentLaunch.tighten(scanned, command: request.command, cwd: cwd, home: home)
            let own = OwnCommandRules.tighten(nested, command: request.command, rules: policy.rules)
            let patched = Self.tightenPatches(own, command: request.command, store: store, home: home, cwd: cwd)
            let waiting = WaitingShellStop.tighten(patched, request: request)
            return AlwaysStopped.tighten(waiting, request: request, home: home) { inner in
                var fresh = EvaluationMemo()
                return run(inner, secretPaths, &fresh)
            }
        }
        // The commands it hides (`pu\sh`, `$( )` bodies) come after every pass
        // above, so a body's deny never displaces a stronger stop on the
        // written text, and each is judged with the same passes.
        let judged = judgingHiddenCommands(request, door: written)
        // Last, once: it reads the hidden commands itself, and looks on disk.
        return SecretFolderStop.tighten(
            judged, command: request.command, inClaudeShell: request.runsInClaudeShell, secretPaths: secretPaths, cwd: cwd)
    }
}
