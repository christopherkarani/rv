import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVUndo

/// `rv observe on` (`GuardConfig.observesAll`): rv watches, never stops.
///
/// Every hook call is decided exactly as guarding decides it: packs,
/// self-protection, secret files, the lean list, the script check and the
/// judge. A call guarding would stop or ask about then runs, with an
/// observed denial row and a decision-log would-be naming the rule, and an
/// undo copy where one applies. So `rv log` lists what rv would have
/// stopped, and why, while nothing gets in the way.
///
/// Unlike host observe and `rv pause` this has no floor (`ObserveFloor`):
/// the owner chose that nothing stops while observing, rv's own files and
/// commands rv cannot read included. It is a separate key so host observe
/// keeps its floor. Turning it on takes the owner check at a terminal
/// (`ObserveRun`); the hook (`rv.c`, `HookObserveAll`) reads the same key
/// and lets a call run when rvd is down, slow or answers with a stop.
///
/// Only the hook's apply is let through: `rv test`, `rv why` and every
/// peek still show the stop guarding would make. An organization policy
/// directory, valid or not, turns it off, as it does in the hook.
enum ObserveAll {
    /// True when `config` (already read) turns it on and the file passes
    /// the same checks the hook makes (`ObserveAllSwitch`): owned by this
    /// user, not a symlink, not writable by others, strict JSON, and no
    /// organization policy directory, signed or not.
    static func applies(_ config: GuardConfig, home: HomeDirectory?) -> Bool {
        guard config.observesAll, let home, ObserveAllSwitch.isOn(home: home) else { return false }
        if case .none = ManagedGate.state(home: home) { return true }
        return false
    }

    /// rvd's budget for one hook call while observing all. The hook stops
    /// waiting `RV_OBSERVE_ALL_EVALUATE_TIMEOUT_MS` (2.5 s) after it sends
    /// and lets the command run, so an undo copy must be done before that:
    /// a copy still being made while the command runs could keep the
    /// state after it. Copies end `UndoHookPoint.replyMargin` before the
    /// deadline, so this budget ends every copy 2 s after rvd received the
    /// call. Rows rvd writes after that still name what ran.
    static let observingHookBudget: Duration = .milliseconds(2_000) + UndoHookPoint.replyMargin

    static func hookBudget(_ budget: Duration, home: HomeDirectory?) -> Duration {
        guard let home, ObserveAllSwitch.isOn(home: home) else { return budget }
        return min(budget, observingHookBudget)
    }
}

extension GatedEvaluate {
    /// The shell door's apply under `rv observe on`: a hook call guarding
    /// stops or asks about runs as a logged would-stop. Its stop rows are
    /// written again as observed rows (the decision log's would-be comes
    /// with them), and a copy is kept first where rv knows how. Anything
    /// else is returned untouched.
    static func lettingRun(
        _ decided: Decided, observesAll: Bool, request: EvaluationRequest, cwd: WorkingDirectory?,
        host: LedgerHost, tool: LedgerTool, now: Date
    ) -> Decided {
        guard observesAll, case .hook = host, decided.result.decision != .allow else { return decided }
        let stop = decided.result
        var effects: [GatedEffect] = decided.effects.compactMap { effect in
            switch effect {
            case .denialRow: nil
            case .judgeLog(let row): .judgeLog(observedJudgeRow(row))
            default: effect
            }
        }
        if let keep = UndoHookPoint.request(
            for: stop, command: request.command, cwd: cwd, host: host, reason: .watched, outside: true) {
            effects.append(.keepCopy(keep))
        }
        let authorization = HookAuthorization.project(result: stop, cwd: cwd)
        if let row = denialRow(
            for: stop, path: nil, host: host, tool: tool, now: now, observed: true,
            wouldBe: ledgerWouldBe(authorization)) {
            effects.append(row)
        }
        return Decided(
            result: stop.observedAllow, effects: effects,
            disposition: .observed(wouldBe: GatedVerdict.WouldBe(result: stop, authorization: authorization)))
    }

    /// The judge-log row of a call `rv observe on` let run: a judge stop
    /// is logged as a would-be under observe (live allow), as it ran.
    static func observedJudgeRow(_ row: GatedEffect.JudgeLogRow) -> GatedEffect.JudgeLogRow {
        guard case .live(let verdict) = row.subject, verdict != .allow else { return row }
        var observed = GatedEffect.JudgeLogRow(
            at: row.at, guardMode: .observe, engine: row.engine, hash: row.hash,
            subject: .wouldBe(verdict, rule: nil), note: row.note, isPeek: row.isPeek, score: row.score)
        observed.isLateResult = row.isLateResult
        observed.call = row.call
        return observed
    }

    /// The file door under `rv observe on`: an Edit or Write guarding
    /// stops runs, with an observed row. Nil: not observing all, not a
    /// hook call, or nothing to let through.
    static func lettingFileRun(
        _ enforced: EvaluationResult, action: FileToolAction, home: HomeDirectory?, host: LedgerHost, now: Date,
        effects: [GatedEffect]
    ) -> (result: EvaluationResult, effects: [GatedEffect])? {
        guard case .hook = host, enforced.decision != .allow,
              ObserveAll.applies(GuardConfig.read(home: home), home: home)
        else { return nil }
        var effects = effects
        if let row = denialRow(
            for: enforced, path: action.path.rawValue, host: host, tool: .file(action.kind), now: now,
            observed: true) {
            effects.append(row)
        }
        return (enforced.observedAllow, effects)
    }
}
