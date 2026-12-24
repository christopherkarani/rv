import Foundation
import RVDomain
import RVEngine
import RVFileStore
import RVHistory
import RVHooks
import RVPolicy
import RVUndo

extension GatedEvaluate {
    /// The host's lean route (`guard.stops: lean`): only the stop list
    /// stops (`HostStopList`); everything else runs and is logged as a
    /// would-stop, once rv has tried to keep a copy of what it may change.
    ///
    /// A command the list lets through still clears the package-script
    /// screen and a live judge, read as an allow; what they return stops
    /// only when it is on the list too (a judge's block is: its rules are a
    /// pack). An inline program no judge scored is text rv cannot read: it
    /// runs. So does a call the judge could not read (failed, late, busy,
    /// loading, circuit open, refused): its rows say not read
    /// (`JudgeRule.notReadRuleID`; Chris, 21 Dec 2026).
    ///
    /// Copies are best effort (`UndoHookPoint.keepFirst`): a copy that
    /// fails, runs out of time or is partial never stops the command; the
    /// undo store's record of it says what was left out.
    func leanPosture(
        _ result: EvaluationResult, request: EvaluationRequest, inputs: EvaluationInputs,
        cwd: WorkingDirectory?, home: HomeDirectory?, now: Date, isPeek: Bool, host: LedgerHost,
        effects: inout [GatedEffect]
    ) -> Posture {
        let reader = HostStopList.Reader(
            cwd: cwd, home: home,
            segmentVerdict: segmentVerdict(.shell(request, inputs: inputs, isPeek: false), cwd: cwd, home: home, now: now),
            command: request.command.rawValue, typesIntoPrograms: request.agentTypesIntoPrograms)
        let copies: [CopyFirst]
        switch HostStopList.ruling(result, command: request.command, reader: reader) {
        case .stops(let stop):
            return .enforced(stop)
        case .runs(let kept):
            copies = kept
        }
        // An allow goes on as it is (a quick reject stays one); a stop the
        // list lets through is screened as the allow it runs as.
        let running = result.decision == .allow ? result : result.observedAllow
        let screened = scriptScreen(
            running, request: request, cwd: cwd, home: home, inputs: inputs, now: now, effects: &effects)
        let command = request.command.rawValue
        if screened.scriptDenied, HostStopList.stops(screened.result, part: command, reader: reader) {
            return .enforced(screened.result)
        }
        let judged = JudgeRuntime.apply(
            to: screened.result, command: request.command,
            inputs: inputs, judge: judge, provenance: request.provenance, now: now,
            cwd: cwd, allowSafeLane: screened.allowSafeLane, isPeek: isPeek, unread: .runs,
            lateLog: Self.lateJudgeLog(home: home))
        if let log = judged.log { effects.append(.judgeLog(log)) }
        if JudgeRuntime.isNotRead(judged.result) == false,
           HostStopList.stops(judged.result, part: command, reader: reader) {
            return .enforced(judged.result)
        }
        if case .allow = result.decision, case .allow = judged.result.decision {
            return .enforced(judged.result)
        }
        // What rv could not read keeps the project's unsaved work too, when
        // rv can tell which project that is.
        var kept = copies
        if HostStopList.cantRead(result) || judged.result.decision != .allow,
           let cwd, let place = LeanStops.unreadPlace(command, cwd: cwd, home: home)
        {
            kept += LeanStops.projectCopies(place, for: command, readings: judged.result.headReadings)
        }
        _ = UndoHookPoint.keepFirst(kept, command: request.command, host: host, home: home, isPeek: isPeek)
        let wouldBe = result.decision == .allow ? judged.result : result
        return .observed(result.observedAllow, wouldBe: wouldBe, basis: .judged)
    }
}
