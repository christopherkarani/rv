import RVDomain
import RVEngine
import RVPolicy

/// What stops even with Files, Git and Disks turned off: wiping the Mac,
/// the home folder or a disk (Chris, 22 Dec 2026, "Always stopped, even
/// with Files, Git and Disks off").
///
/// A pack the owner turned off is read again, and only a catastrophe
/// (`ObserveCatastrophe`, the same list watch mode never lets through)
/// comes back as a stop. Everything else the pack would have stopped runs,
/// as the owner asked: `rm -rf ~/Documents` with Files off, `rm -rf ~`
/// never.
package enum AlwaysStopped {
    /// Whether `command`, or any command it launches, is one of these:
    /// what no exception may be saved for. Running out of time reads as yes.
    package static func covers(
        _ command: ShellCommand, home: HomeDirectory?, read: (ShellCommand) async -> EvaluationResult
    ) async -> Bool {
        guard let parts = ObserveFloor.catastropheSegments(command, inTime: { true }) else { return true }
        for part in [command.rawValue] + parts where part.isEmpty == false {
            let verdict = await read(ShellCommand(rawValue: part))
            if ObserveCatastrophe.isCatastrophic(verdict, command: part, home: home) { return true }
        }
        return false
    }

    static func tighten(
        _ result: EvaluationResult, request: EvaluationRequest, home: HomeDirectory?,
        read: (EvaluationRequest) -> EvaluationResult
    ) -> EvaluationResult {
        let off = dayOnePackIDs.filter { request.enabledPacks.contains($0) == false }
        guard off.isEmpty == false,
              ObserveCatastrophe.isCatastrophic(result, command: request.command.rawValue, home: home) == false
        else { return result }
        guard let parts = ObserveFloor.catastropheSegments(request.command, inTime: { HookCutoff.passed == false }) else {
            return VerdictFloor.hold(result, HookCutoff.result)
        }
        for part in [request.command.rawValue] + parts where part.isEmpty == false {
            guard HookCutoff.passed == false else { return VerdictFloor.hold(result, HookCutoff.result) }
            var inner = request
            inner.command = ShellCommand(rawValue: part)
            inner.enabledPacks += off
            let verdict = read(inner)
            guard ObserveCatastrophe.isCatastrophic(verdict, command: part, home: home) else { continue }
            return VerdictFloor.hold(result, EvaluationResult(
                outcome: verdict.outcome, matchingView: result.matchingView, analysis: verdict.analysis))
        }
        return result
    }
}
