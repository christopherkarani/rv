import Foundation
import RVDomain
import RVEngine
import RVFileStore
import RVHistory
import RVHooks
import RVPolicy
import RVUndo

extension GatedEvaluate {
    /// The watched posture for a deny the lean stop list cuts
    /// (`LeanStops`), or nil when it stops.
    ///
    /// The cut stops are only the packs' and semantics' verdicts. With them
    /// read as allows, the command must still clear the rest of enforce:
    /// the package-script screen, the packs-only floor over an inline
    /// program no judge scored, and a live judge. Otherwise a cut first
    /// segment would carry a program enforce refuses on its own
    /// (`echo hi > /tmp/x; python3 -c 'import shutil; shutil.rmtree(…)'`).
    func leanWatched(
        _ result: EvaluationResult, request: EvaluationRequest, inputs: EvaluationInputs,
        cwd: WorkingDirectory?, home: HomeDirectory?, now: Date, isPeek: Bool, host: LedgerHost, effects: inout [GatedEffect]
    ) -> Posture? {
        let door = Door.shell(request, inputs: inputs, isPeek: false)
        let segments = segmentVerdict(door, cwd: cwd, home: home, now: now)
        // A command rv cannot read through runs on the same terms, once the
        // project's unsaved work is kept (`LeanStops.cantCheckCopies`).
        func floorContext(unread: Bool) -> ObserveFloor.Context {
            var context = ObserveFloor.Context(
                home: home, cwd: cwd, segmentVerdict: segments, rulesVerdict: rulesVerdict(door, home: home))
            context.runsUnread = unread
            return context
        }
        let unread = LeanStops.cantCheckCopies(
            result, command: request.command, cwd: cwd, home: home, segmentVerdict: segments)
        guard let copies = LeanStops.demotion(result, command: request.command, cwd: cwd, home: home, segmentVerdict: segments)
                ?? unread,
              case .observed = ObserveFloor.rule(
                  result, door: door.observeFloor, context: floorContext(unread: unread != nil))
        else { return nil }
        var screenEffects: [GatedEffect] = []
        let screened = scriptScreen(
            result.observedAllow, request: request, cwd: cwd, home: home, inputs: inputs, now: now,
            effects: &screenEffects)
        // An inline program the screen or judge cannot score runs on the
        // same terms (scanned, project copied first), cut or not.
        let place = cwd.flatMap { LeanStops.unreadPlace(request.command.rawValue, cwd: $0, home: home) }
        let stillUnread = { (read: EvaluationResult) in
            LeanStops.cantCheck(read, command: request.command.rawValue, place: place)
        }
        guard screened.scriptDenied == false || stillUnread(screened.result) else { return nil }
        let judged = JudgeRuntime.apply(
            to: screened.result, command: request.command,
            inputs: inputs, judge: judge, provenance: request.provenance, now: now,
            cwd: cwd, allowSafeLane: screened.allowSafeLane, isPeek: isPeek,
            lateLog: Self.lateJudgeLog(home: home))
        if let log = judged.log { effects.append(.judgeLog(log)) }
        // A copy-first cut runs only once its copies are kept whole.
        // A cut whose program the judge could not score keeps the project too.
        var kept = copies
        if judged.result.decision != .allow, unread == nil {
            guard let place else { return nil }
            kept += LeanStops.projectCopies(
                place, for: request.command.rawValue, readings: judged.result.headReadings)
        }
        guard judged.result.decision == .allow || stillUnread(judged.result),
              UndoHookPoint.keepFirst(kept, command: request.command, host: host, home: home, isPeek: isPeek)
        else { return nil }
        return .observed(result.observedAllow, wouldBe: result, basis: .judged)
    }

    /// The lean stop list's run of an allowed command whose inline program
    /// no judge could score (`python3 - <<'EOF'`, `node -e`): the packs-only
    /// floor makes it `inlineProgramNeedsJudge`, and like every command rv
    /// cannot read through (`LeanStops.cantCheck`) it runs once the text
    /// scan finds nothing undo cannot take back, the observe floor lets it,
    /// and the project's unsaved work is kept. Nil: it stops as enforce has it.
    func leanUnreadProgram(
        _ result: EvaluationResult, judged: EvaluationResult, request: EvaluationRequest, inputs: EvaluationInputs,
        cwd: WorkingDirectory?, home: HomeDirectory?, now: Date, isPeek: Bool, host: LedgerHost
    ) -> Posture? {
        guard case .allow = result.decision, let cwd,
              let place = LeanStops.unreadPlace(request.command.rawValue, cwd: cwd, home: home),
              LeanStops.cantCheck(judged, command: request.command.rawValue, place: place)
        else { return nil }
        let door = Door.shell(request, inputs: inputs, isPeek: false)
        var context = ObserveFloor.Context(
            home: home, cwd: cwd, segmentVerdict: segmentVerdict(door, cwd: cwd, home: home, now: now),
            rulesVerdict: rulesVerdict(door, home: home))
        context.runsUnread = true
        guard case .observed = ObserveFloor.rule(result, door: door.observeFloor, context: context),
              UndoHookPoint.keepFirst(
                  LeanStops.projectCopies(place, for: request.command.rawValue, readings: judged.headReadings),
                  command: request.command, host: host, home: home, isPeek: isPeek)
        else { return nil }
        return .observed(result.observedAllow, wouldBe: judged, basis: .judged)
    }
}
