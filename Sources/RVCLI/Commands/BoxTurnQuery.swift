import Foundation
import RVIsolation

/// Read-only questions about a running box's turns, for `rv term`: the
/// same helper call as `rv undo` (``UndoTurns/run``), never printing, and
/// nil on any failure (no helper, no running box, an older image, an
/// answer that does not read) or off macOS.
enum BoxTurnQuery {
    /// The seat's undoable turns, newest first (`rv-box-turns list`).
    static func list(project: String, id: BoxProjectID, seat: String?) -> [BoxTurn]? {
        guard let ran = ask(.list, project: project, id: id, seat: seat),
            case .listed(let turns) = BoxTurns.outcome(verb: .list, status: ran.status, stdout: ran.stdout, stderr: ran.stderr)
        else { return nil }
        return turns
    }

    /// Busy or idle since when, and what changed since the newest
    /// checkpoint (`rv-box-turns now`).
    static func now(project: String, id: BoxProjectID, seat: String?) -> BoxTurnNow? {
        guard let ran = ask(.now, project: project, id: id, seat: seat) else { return nil }
        return BoxTurns.now(status: ran.status, stdout: ran.stdout)
    }

    /// Every busy and idle mark, oldest first (`rv-box-turns log`); nil
    /// from an image without it.
    static func marks(project: String, id: BoxProjectID, seat: String?) -> [BoxTurnMark]? {
        guard let ran = ask(.log, project: project, id: id, seat: seat) else { return nil }
        return BoxTurns.marks(status: ran.status, stdout: ran.stdout)
    }

    private static func ask(
        _ verb: BoxTurnVerb, project: String, id: BoxProjectID, seat: String?
    ) -> (status: Int32, stdout: String, stderr: String)? {
        #if os(macOS)
        guard let helper = MicroVMHelper.locate(workspace: project) else { return nil }
        return BoxTurnHelper.run(
            BoxTurns.helperArguments(helper: helper, id: id, project: project, verb: verb, seat: seat))
        #else
        return nil
        #endif
    }
}
