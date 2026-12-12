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

    /// A unified diff of `span`, of one path when given (`rv-box-turns
    /// diff`). Its text is the guest's: show it through a terminal-safe
    /// filter.
    static func diff(
        project: String, id: BoxProjectID, seat: String?, span: BoxTurnSpan, path: BoxTurnPath? = nil
    ) -> BoxTurnDiff? {
        guard let ran = ask(.diff(span, path: path), project: project, id: id, seat: seat) else { return nil }
        return BoxTurns.diff(status: ran.status, stdout: ran.stdout)
    }

    /// The files `span` changed with line counts (`rv-box-turns stat`).
    static func stat(project: String, id: BoxProjectID, seat: String?, span: BoxTurnSpan) -> BoxTurnStat? {
        guard let ran = ask(.stat(span), project: project, id: id, seat: seat) else { return nil }
        return BoxTurns.stat(status: ran.status, stdout: ran.stdout)
    }

    /// What rewinding to the end of `turn` would take back
    /// (`rv-box-turns preview`). Changes nothing.
    static func preview(project: String, id: BoxProjectID, seat: String?, turn: BoxTurnNumber) -> BoxTurnPreview? {
        guard let ran = ask(.preview(turn), project: project, id: id, seat: seat) else { return nil }
        return BoxTurns.preview(status: ran.status, stdout: ran.stdout)
    }

    /// Puts `path` back as it was before `turn`, the newer state set aside
    /// first (`rv-box-turns restore`). The person's call, never automatic.
    static func restore(
        project: String, id: BoxProjectID, seat: String?, turn: BoxTurnNumber, path: BoxTurnPath
    ) -> BoxTurnChange {
        change(.restore(turn, path: path), project: project, id: id, seat: seat)
    }

    /// Rewinds to the end of `turn` in one step (`rv-box-turns rewind`).
    static func rewind(project: String, id: BoxProjectID, seat: String?, turn: BoxTurnNumber) -> BoxTurnChange {
        change(.rewind(turn), project: project, id: id, seat: seat)
    }

    /// Brings back what the most recent undo or rewind took back
    /// (`rv-box-turns redo`).
    static func redo(project: String, id: BoxProjectID, seat: String?) -> BoxTurnChange {
        change(.redo, project: project, id: id, seat: seat)
    }

    private static func change(_ call: BoxTurnCall, project: String, id: BoxProjectID, seat: String?) -> BoxTurnChange {
        guard let ran = ask(call, project: project, id: id, seat: seat) else {
            return .failed("\(MicroVMHelper.executableName) did not answer")
        }
        return BoxTurns.change(call: call, status: ran.status, stdout: ran.stdout, stderr: ran.stderr)
    }

    private static func ask(
        _ call: BoxTurnCall, project: String, id: BoxProjectID, seat: String?
    ) -> (status: Int32, stdout: String, stderr: String)? {
        #if os(macOS)
        guard let helper = MicroVMHelper.locate(workspace: project) else { return nil }
        return BoxTurnHelper.run(
            BoxTurns.helperArguments(helper: helper, id: id, project: project, call: call, seat: seat))
        #else
        return nil
        #endif
    }
}
