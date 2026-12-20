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
    /// How often boxes are asked when no agent in them is working.
    static let askQuiet: TimeInterval = 20

    /// The box a run's project belongs to, when its holder answers.
    static func target(project: String) -> (project: String, id: BoxProjectID)? {
        UndoTurns.target(cwd: project)
    }

    /// One box's answer: the run it is for, whether its holder answered,
    /// and its turns.
    struct Answer: Sendable {
        var runtime: String
        var reachable: Bool?
        var turns: [TermTurn]?
        var current: TermTurnNow?
    }

    /// What to ask: per folder only the newest run that may still be
    /// running (`TermRunLedger.candidates`), as (runtime, project).
    static func targets(_ state: TermState) -> [(runtime: String, project: String)] {
        state.runLedger.candidates(now: state.now).map { ($0.runtime, $0.project) }
    }

    /// Asks each box. It runs helper processes and can take seconds, so
    /// the interactive loop calls it off the thread that draws and reads
    /// keys. A holder that does not answer means the box is not running
    /// (only on a Mac, where boxes have holders).
    static func ask(_ targets: [(runtime: String, project: String)]) -> [Answer] {
        targets.map { runtime, project in
            guard let target = target(project: project) else {
                #if os(macOS)
                return Answer(runtime: runtime, reachable: false)
                #else
                return Answer(runtime: runtime, reachable: nil)
                #endif
            }
            let listed = BoxTurnQuery.list(project: target.project, id: target.id, seat: nil).map(Self.turns)
            let marks = BoxTurnQuery.marks(project: target.project, id: target.id, seat: nil)?.map { (busy: $0.busy, at: $0.at) }
            let turns = listed.map { TermTurns.merge(checkpoints: $0, marks: marks) }
            let now = BoxTurnQuery.now(project: target.project, id: target.id, seat: nil).map(Self.now)
            return Answer(runtime: runtime, reachable: true, turns: turns, current: now)
        }
    }

    static func apply(_ answers: [Answer], to state: inout TermState) {
        for answer in answers {
            state.setTurns(runtime: answer.runtime, turns: answer.turns, current: answer.current,
                                     reachable: answer.reachable)
        }
    }

    /// Asks and applies in one go, for `--once` and right after an undo.
    static func refresh(_ state: inout TermState) {
        apply(ask(targets(state)), to: &state)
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

    /// Runs this rv's own `rv box done` in `project`, on this terminal,
    /// and returns its exit status (nil when it could not start).
    static func boxDone(in project: String) -> Int32? {
        guard let rv = Bundle.main.executablePath ?? CommandLine.arguments.first,
            FileManager.default.fileExists(atPath: project)
        else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: rv)
        process.arguments = ["box", "done"]
        process.currentDirectoryURL = URL(fileURLWithPath: project)
        do { try process.run() } catch { return nil }
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// Runs `rv <agent> <arguments>` in a run's folder on this terminal and
    /// waits for the agent to exit. Nil when it could not start.
    static func runAgent(_ request: TermEnterRequest) -> Int32? {
        guard let rv = Bundle.main.executablePath ?? CommandLine.arguments.first,
            FileManager.default.fileExists(atPath: request.project)
        else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: rv)
        process.arguments = [request.agent] + request.arguments
        process.currentDirectoryURL = URL(fileURLWithPath: request.project)
        do { try process.run() } catch { return nil }
        process.waitUntilExit()
        return process.terminationStatus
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
