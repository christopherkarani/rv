import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVPolicy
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
        if let helper = MicroVMHelper.locate(workspace: target.project) {
            let ran = BoxTurnHelper.run(BoxTurns.helperArguments(
                helper: helper, id: target.id, project: target.project, verb: verb, seat: seat))
            outcome = ran.map { BoxTurns.outcome(verb: verb, status: $0.status, stdout: $0.stdout, stderr: $0.stderr) }
                ?? .failed("\(MicroVMHelper.executableName) did not start")
        } else {
            outcome = .failed("\(MicroVMHelper.executableName) is not installed next to rv")
        }
        if fallsBackToCopies(outcome, seat: seat) { return false }
        screen.lines(outcome).forEach { print($0) }
        let status = UndoTurnScreen.exitStatus(outcome)
        if status != 0 { throw ExitCode(status) }
        return true
    }
}

/// The words of `rv undo` in a box.
struct UndoTurnScreen {
    private typealias Glyph = CommandVocabulary.Glyph

    let base: UndoScreen

    private func paint(_ text: String, _ ink: String) -> String { base.paint(text, ink) }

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
        let files = turn.files == 1 ? "1 file" : "\(TryScreen.grouped(turn.files)) files"
        let names = turn.names.map(UndoText.plain)
        guard names.isEmpty == false else { return files }
        let more = turn.files > names.count ? " +\(turn.files - names.count)" : ""
        return "\(files) · \(names.joined(separator: ", "))\(more)"
    }

    static func label(_ turn: BoxTurn) -> String {
        switch turn.kind {
        case .turn: "turn"
        case .start: "since start"
        case .other: "changes"
        }
    }

    func lines(_ outcome: BoxTurnOutcome) -> [String] {
        let palette = base.palette
        switch outcome {
        case .listed(let turns) where turns.isEmpty:
            return ["  \(paint(Glyph.rv.rawValue, palette.heading)) No turns to rewind in this box yet."]
        case .listed(let turns):
            var lines = turns.map { turn in
                "  \(paint(base.clock(turn.recordedAt), palette.muted))  \(turn.number)  \(Self.label(turn))  "
                    + paint(Self.amount(turn), palette.muted)
            }
            lines.append("  " + paint("\(Glyph.next.rawValue) rv undo", palette.heading) + paint("  rewinds 1, the newest", palette.muted))
            return lines
        case .undone(let turn, let aside):
            let what = turn.kind == .start ? "everything since the session began" : "the last turn"
            var lines = [
                "  \(paint("\(Glyph.done.rawValue) Rewound", palette.allow)) \(what) "
                    + paint("(\(base.clock(turn.recordedAt)))", palette.muted) + ": \(Self.amount(turn))",
            ]
            if let aside, aside > 0 {
                lines.append("  " + paint("Changed since then: \(aside == 1 ? "1 file" : "\(aside) files"), kept in the box's turn record.", palette.muted))
            }
            lines.append("  " + paint("\(Glyph.next.rawValue) rv undo", palette.heading) + paint("  goes one more turn back", palette.muted))
            return lines
        case .nothing:
            return ["  \(paint(Glyph.rv.rawValue, palette.heading)) No turn to rewind in this box: it is where the record starts."]
        case .notRunning:
            return [
                "  \(paint(Glyph.rv.rawValue, palette.heading)) No agent runs in this box now; turns rewind while one does.",
                "  " + paint("Detach with Ctrl-] d, then rv undo. What came home is reviewed by rv box done.", palette.muted),
            ]
        case .failed(let why):
            return ["  " + paint("\(Glyph.stopped.rawValue) Not rewound: \(UndoText.plain(why)).", palette.deny)]
        }
    }

    func needsTerminal() -> [String] {
        [
            "  Rewinding a turn is the person's call, at a terminal.",
            "  " + paint("\(Glyph.next.rawValue) \(CommandVocabulary.Command.undo.invocation)", base.palette.heading),
        ]
    }
}
