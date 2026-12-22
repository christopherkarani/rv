import RVDomain
import RVHistory
import RVUndo

extension GatedEvaluate {
    /// Whether the hook door would let `result`'s ask-tier stop run once rv
    /// kept a way back (`askRanWithWayBack`), as far as the command alone
    /// says: rv has a copy to keep and it is the right repository. For `rv
    /// why`, which shows it as "runs, with a way back"; the hook door still
    /// stops it when the copy cannot be kept.
    package static func runsWithWayBack(_ result: EvaluationResult, command: ShellCommand, cwd: WorkingDirectory?) -> Bool {
        guard case .deny = result.decision, HookAuthorization.project(result: result, cwd: cwd) == .ask,
              AskTier.of(result) == .ask,
              let keep = UndoHookPoint.request(
                  for: result, command: command, cwd: cwd, host: .hook(.claude), reason: .asked, deadline: nil)
        else { return false }
        return UndoHookPoint.keepsTheRightRepository(keep, command: command)
    }
}
