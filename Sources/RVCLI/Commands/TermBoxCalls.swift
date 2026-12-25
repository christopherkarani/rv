import Foundation
import RVIsolation
import RVTerm

/// Runs what rv term's changes and rewind pages ask a box (`TermBoxCall`)
/// and hands the answer back. Reads (stat, diff, turns, preview) change
/// nothing; restore, rewind and redo run only after the person at the
/// owner's terminal pressed for them. Off a Mac, or with no box running,
/// every call answers "unavailable", never a guess.
enum TermBoxCalls {
    static func perform(_ call: TermBoxCall, on state: inout TermState) {
        switch call {
        case .stat(let project, let span):
            guard let target = TermBox.target(project: project), let wire = wire(span) else {
                return state.applyStat(nil, total: 0, unavailable: notRunning)
            }
            let stat = BoxTurnQuery.stat(project: target.project, id: target.id, seat: nil, span: wire)
            state.applyStat(stat.map { $0.listed.map(file) }, total: stat?.files ?? 0,
                            unavailable: stat == nil ? "The box did not answer; an older agent image can't show changes" : nil)
        case .diff(let project, let span, let path):
            guard let target = TermBox.target(project: project), let wire = wire(span) else {
                return state.applyDiff([notRunning], cut: false, for: path)
            }
            guard let typed = BoxTurnPath(path) else {
                return state.applyDiff(["rv can't ask the box for a file named like this"], cut: false, for: path)
            }
            let diff = BoxTurnQuery.diff(project: target.project, id: target.id, seat: nil, span: wire, path: typed)
            state.applyDiff(diff.map { $0.text.components(separatedBy: "\n") }, cut: diff?.cut ?? false, for: path)
        case .restore(let project, let back, let path):
            guard let target = TermBox.target(project: project), let turn = BoxTurnNumber(back), let typed = BoxTurnPath(path) else {
                return state.finishRestore(ok: false, line: "Not taken back: \(notRunning)", path: path)
            }
            let outcome = line(BoxTurnQuery.restore(project: target.project, id: target.id, seat: nil, turn: turn, path: typed),
                               file: path)
            state.finishRestore(ok: outcome.ok, line: outcome.line, path: path)
        case .turns(let project):
            guard let target = TermBox.target(project: project) else { return state.applyTurns(nil, unavailable: notRunning) }
            let listed = BoxTurnQuery.list(project: target.project, id: target.id, seat: nil)
            state.applyTurns(listed.map { $0.map(turn) })
        case .preview(let project, let back):
            guard let target = TermBox.target(project: project), let number = BoxTurnNumber(back) else {
                return state.applyPreview(nil, unavailable: notRunning)
            }
            let preview = BoxTurnQuery.preview(project: target.project, id: target.id, seat: nil, turn: number)
            state.applyPreview(preview.map {
                TermRewindPreview(back: $0.turn, turnsBack: $0.turnsBack, files: $0.stat.listed.map(file), total: $0.stat.files)
            })
        case .rewind(let project, let back):
            guard let target = TermBox.target(project: project), let number = BoxTurnNumber(back) else {
                return state.finishRewind(ok: false, line: "Not rewound: \(notRunning)")
            }
            let outcome = line(BoxTurnQuery.rewind(project: target.project, id: target.id, seat: nil, turn: number), file: nil)
            state.finishRewind(ok: outcome.ok, line: outcome.line)
        case .redo(let project):
            guard let target = TermBox.target(project: project) else {
                return state.finishRewind(ok: false, line: "Nothing brought back: \(notRunning)")
            }
            let outcome = line(BoxTurnQuery.redo(project: target.project, id: target.id, seat: nil), file: nil)
            state.finishRewind(ok: outcome.ok, line: outcome.line)
        }
    }

    static let notRunning = "no agent runs in this box now"

    static func wire(_ span: TermChangeSpan) -> BoxTurnSpan? {
        switch span {
        case .now: .now
        case .all: .all
        case .turn(let back): BoxTurnNumber(back).map { .turn($0) }
        }
    }

    static func file(_ stat: BoxTurnFileStat) -> TermChangedFile {
        TermChangedFile(name: TermText.clean(stat.name), added: stat.added, removed: stat.removed)
    }

    static func turn(_ turn: BoxTurn) -> TermRewindTurn {
        TermRewindTurn(back: turn.number, ended: turn.recordedAt, files: turn.files, names: turn.names.map(TermText.clean),
                       start: turn.kind == .start)
    }

    /// A change in rv's words. Nothing claims more than the guest reported.
    static func line(_ change: BoxTurnChange, file: String?) -> (ok: Bool, line: String) {
        func files(_ count: Int) -> String { count == 1 ? "1 file" : "\(count) files" }
        func aside(_ count: Int?) -> String { count.map { $0 > 0 ? " · \(files($0)) newer kept aside" : "" } ?? "" }
        switch change {
        case .restored(_, let removed, let setAside):
            let name = TermText.clean(file ?? "the file")
            return (true, "\(name) \(removed ? "removed, as it was then" : "taken back")\(aside(setAside))")
        case .rewound(let turns, let count, _, let setAside):
            return (true, "Rewound \(turns == 1 ? "1 turn" : "\(turns) turns") · \(files(count)) back\(aside(setAside)) · r brings them back")
        case .redone(let turns, let count, _, let setAside):
            return (true, "Brought back \(turns == 1 ? "1 turn" : "\(turns) turns") · \(files(count))\(aside(setAside))")
        case .nothing:
            return (false, file == nil ? "Nothing to rewind or bring back" : "Nothing to take back: it is already so")
        case .notRunning:
            return (false, notRunning.prefix(1).uppercased() + notRunning.dropFirst())
        case .failed(let why):
            return (false, "Nothing changed: \(TermText.clean(why))")
        }
    }
}
