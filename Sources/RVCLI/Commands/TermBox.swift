#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVIsolation
import RVTerm

/// What rv term asks a running box: its turns and the turn in progress
/// (the same guest calls `rv undo` makes), and the undo `u` asks for.
/// Every answer is read-only except `undo`, which runs only when the
/// person at the owner's terminal confirmed it.
enum TermBox {
    /// How often a running box is asked, at most.
    static let askEvery: TimeInterval = 3

    /// The box a run's project belongs to, when its holder answers.
    static func target(project: String) -> (project: String, id: BoxProjectID)? {
        UndoTurns.target(cwd: project)
    }

    /// Reads turns for every running run into `state`. Only the first
    /// agent in a workspace is asked: a joining agent's seat is not known
    /// from the run, and showing the main seat's turns as its own would be
    /// wrong.
    static func refresh(_ state: inout TermState) {
        var seen = Set<String>()
        let running = state.runLedger.facts.values.filter { $0.ended == nil }.sorted { $0.started < $1.started }
        for run in running {
            let workspace = run.workspace ?? run.runtime
            guard !seen.contains(workspace) else { continue }
            seen.insert(workspace)
            guard let target = target(project: run.project) else {
                state.runLedger.setTurns(runtime: run.runtime, turns: nil, current: nil)
                continue
            }
            let turns = BoxTurnQuery.list(project: target.project, id: target.id, seat: nil).map(Self.turns)
            let now = BoxTurnQuery.now(project: target.project, id: target.id, seat: nil).map(Self.now)
            state.runLedger.setTurns(runtime: run.runtime, turns: turns, current: now)
        }
    }

    /// The guest lists newest first, numbered from 1; rv term counts from
    /// the oldest.
    static func turns(_ listed: [BoxTurn]) -> [TermTurn] {
        let count = listed.count
        return listed.reversed().map { turn in
            TermTurn(number: count - turn.number + 1, ended: turn.recordedAt, kind: turn.kind == .start ? .start : .turn,
                     files: turn.files, names: turn.names)
        }
    }

    static func now(_ now: BoxTurnNow) -> TermTurnNow {
        let state: TermTurnNow.State = switch now.state {
        case .busy: .busy
        case .idle: .idle
        case .unknown: .unknown
        }
        return TermTurnNow(state: state, since: now.since, files: now.files, names: now.names)
    }

    /// Runs one confirmed undo; the line says what came of it.
    static func undo(_ request: TermUndoRequest) -> (ok: Bool, line: String) {
        guard let target = target(project: request.project) else {
            return (false, "No agent runs in this box now; turns rewind while one does")
        }
        #if os(macOS)
        guard let helper = MicroVMHelper.locate(workspace: target.project) else {
            return (false, "\(MicroVMHelper.executableName) is not installed next to rv")
        }
        let outcome = BoxTurnHelper.run(BoxTurns.helperArguments(
            helper: helper, id: target.id, project: target.project, verb: .undo, seat: nil))
            .map { BoxTurns.outcome(verb: .undo, status: $0.status, stdout: $0.stdout, stderr: $0.stderr) }
            ?? .failed("\(MicroVMHelper.executableName) did not start")
        return line(outcome)
        #else
        return (false, "Turns rewind only in a box on a Mac")
        #endif
    }

    static func line(_ outcome: BoxTurnOutcome) -> (ok: Bool, line: String) {
        switch outcome {
        case .undone(let turn, let aside):
            let files = turn.files == 1 ? "1 file" : "\(turn.files) files"
            let kept = aside.map { $0 > 0 ? " · \($0) newer kept aside" : "" } ?? ""
            return (true, "Rewound \(turn.kind == .start ? "to where the session began" : "the newest turn") · \(files)\(kept)")
        case .nothing: return (false, "No turn to rewind in this box")
        case .notRunning: return (false, "No agent runs in this box now; turns rewind while one does")
        case .listed: return (false, "The box did not rewind anything")
        case .failed(let why): return (false, "Not rewound: \(TermText.clean(why))")
        }
    }
}
