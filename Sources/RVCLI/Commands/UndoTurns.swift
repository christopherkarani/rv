import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVPolicy
import RVTheme
import RVUndo
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// `rv undo` while an agent works in a box: rewinds the agent's last turn
/// in the box's project tree, at once, where the agent sees it. Each turn
/// is recorded in the guest when it ends (``BoxTurnVerb``); `rv undo`
/// again goes one more turn back; `rv undo --list` shows them. Nothing in
/// the real folder changes: the work reaches it only through the box's
/// homecoming and `rv box done`, as before.
///
/// Only the person at the Mac starts it: the holder socket is the Mac
/// user's, out of the guest's reach, and a rewind needs a terminal.
enum UndoTurns {
    /// The open box `cwd` belongs to; nil when no agent runs in a box here
    /// (then `rv undo` is about rv's copies, as before).
    static func target(cwd: String) -> (project: String, id: BoxProjectID)? {
        #if os(macOS)
        guard let resolved = realpath(cwd, nil) else { return nil }
        defer { free(resolved) }
        return BoxTurns.target(canonicalWorkingDirectory: String(cString: resolved), uid: getuid()) { path in
            var info = stat()
            return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFSOCK
        }
        #else
        return nil
        #endif
    }

    /// Whether `rv undo` turns to rv's copies after asking the box: no agent
    /// runs there (a holder socket left behind), and no seat was named.
    static func fallsBackToCopies(_ outcome: BoxTurnOutcome, seat: String?) -> Bool {
        outcome == .notRunning && seat == nil
    }

    /// `seat`: a joining agent's seat (`codex-1`), nil for the main seat;
    /// each seat keeps its own turns. False, with nothing printed, when no
    /// agent runs in the box after all (the holder is gone): `rv undo` is
    /// then about rv's copies, as anywhere else.
    @discardableResult
    static func run(
        _ target: (project: String, id: BoxProjectID), seat: String? = nil, list: Bool, screen: UndoTurnScreen,
        terminal: Bool
    ) throws -> Bool {
        let verb: BoxTurnVerb = list ? .list : .undo
        guard verb == .list || terminal else {
            screen.needsTerminal().forEach { print($0) }
            throw ExitCode(1)
        }
        let outcome: BoxTurnOutcome
        // `⠋ Rewinding…` on stderr while the box rewinds, at a terminal only.
        let spinner = verb == .undo ? InkSpinner.start("Rewinding…", palette: screen.base.palette) : nil
        let began = ContinuousClock.now
        if let helper = MicroVMHelper.locate(workspace: target.project) {
            let ran = BoxTurnHelper.run(BoxTurns.helperArguments(
                helper: helper, id: target.id, project: target.project, verb: verb, seat: seat))
            outcome = ran.map { BoxTurns.outcome(verb: verb, status: $0.status, stdout: $0.stdout, stderr: $0.stderr) }
                ?? .failed("\(MicroVMHelper.executableName) did not start")
        } else {
            outcome = .failed("\(MicroVMHelper.executableName) is not installed next to rv")
        }
        spinner?.stop()
        let took = ContinuousClock.now - began
        let seconds = Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
        if fallsBackToCopies(outcome, seat: seat) { return false }
        screen.lines(outcome, seconds: seconds).forEach { print($0) }
        let status = UndoTurnScreen.exitStatus(outcome)
        if status != 0 { throw ExitCode(status) }
        return true
    }
}

/// The words of `rv undo` in a box, in rv ink:
///
///     ◆ rv undo the last turn · 14:02
///     ✓ Rewound 3 files clock.ts, clock.spec.ts +1 [0.4s]
///
///     > Again goes one more turn back: rv undo
struct UndoTurnScreen {
    let base: UndoScreen

    private var ink: Ink { base.ink }

    static func exitStatus(_ outcome: BoxTurnOutcome) -> Int32 {
        switch outcome {
        case .listed(let turns): turns.isEmpty ? 2 : 0
        case .undone: 0
        case .nothing: 2
        case .notRunning, .failed: 1
        }
    }

    /// `3 files · src/a.swift, src/b.swift, README`.
    static func amount(_ turn: BoxTurn) -> String {
        let (files, names) = parts(turn)
        return names.map { "\(files) · \($0)" } ?? files
    }

    /// `3 files` and `src/a.swift, src/b.swift +1`, the names made safe.
    static func parts(_ turn: BoxTurn) -> (files: String, names: String?) {
        let files = turn.files == 1 ? "1 file" : "\(TryScreen.grouped(turn.files)) files"
        let names = turn.names.map(UndoText.plain)
        guard names.isEmpty == false else { return (files, nil) }
        let more = turn.files > names.count ? " +\(turn.files - names.count)" : ""
        return (files, names.joined(separator: ", ") + more)
    }

    static func label(_ turn: BoxTurn) -> String {
        switch turn.kind {
        case .turn: "turn"
        case .start: "since start"
        case .other: "changes"
        }
    }

    /// `seconds`: how long the rewind took, for the `✓` line.
    func lines(_ outcome: BoxTurnOutcome, seconds: Double? = nil) -> [String] {
        switch outcome {
        case .listed(let turns) where turns.isEmpty:
            return [ink.rv("undo") + ink.detail(" no turns to rewind in this box yet")]
        case .listed(let turns):
            var lines = turns.map { turn in
                "  \(ink.detail(base.clock(turn.recordedAt)))  \(turn.number)  \(Self.label(turn))  "
                    + ink.detail(Self.amount(turn))
            }
            lines.append("")
            lines.append(ink.hint("Rewind the newest:", command: "rv undo"))
            return lines
        case .undone(let turn, let aside):
            let what = turn.kind == .start ? "everything since the session began" : "the last turn"
            let (files, names) = Self.parts(turn)
            var lines = [
                ink.rv("undo") + " \(what)" + ink.detail(" · \(base.clock(turn.recordedAt))"),
                ink.doneLine("Rewound \(files)" + (names.map { " " + ink.detail($0) } ?? ""), seconds: seconds),
            ]
            if let aside, aside > 0 {
                lines.append("  " + ink.detail("Changed since then: \(aside == 1 ? "1 file" : "\(aside) files"), kept in the box's turn record."))
            }
            lines.append("")
            lines.append(ink.hint("Again goes one more turn back:", command: "rv undo"))
            return lines
        case .nothing:
            return [ink.rv("undo") + ink.detail(" no turn to rewind in this box: it is where the record starts")]
        case .notRunning:
            return [
                ink.rv("undo") + ink.detail(" no agent runs in this box now; turns rewind while one does"),
                "  " + ink.detail("Detach with Ctrl-] d, then rv undo. What came home is reviewed by rv box done."),
            ]
        case .failed(let why):
            return ["\(ink.stopped) Not rewound: \(UndoText.plain(why))."]
        }
    }

    func needsTerminal() -> [String] {
        [
            "Rewinding a turn is the person's call, at a terminal.",
            ink.hint("", command: CommandVocabulary.Command.undo.invocation),
        ]
    }
}
