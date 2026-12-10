import Foundation
import RVIsolation
import RVTheme
import Testing
@testable import RVCLI

/// `rv undo` in a box: its words and exit codes.
@Suite("rv undo in a box")
struct UndoTurnScreenTests {
    static let at = Date(timeIntervalSince1970: 1_800_000_000)

    var screen: UndoTurnScreen {
        var base = UndoScreen(palette: colorOffPalette, home: "/Users/chris")
        base.timeZone = TimeZone(identifier: "UTC")!
        return UndoTurnScreen(base: base)
    }

    static func turn(_ number: Int, files: Int, names: [String], kind: BoxTurn.Kind = .turn) -> BoxTurn {
        BoxTurn(number: number, recordedAt: at, kind: kind, files: files, names: names)
    }

    @Test func aRewindSaysWhatCameBack() {
        #expect(screen.lines(.undone(Self.turn(1, files: 5, names: ["a.swift", "b.swift", "c.swift"]), setAside: 1)) == [
            "  ✓ Rewound the last turn (08:00): 5 files · a.swift, b.swift, c.swift +2",
            "  Changed since then: 1 file, kept in the box's turn record.",
            "  → rv undo  goes one more turn back",
        ])
        #expect(screen.lines(.undone(Self.turn(1, files: 1, names: ["x"], kind: .start), setAside: nil)).first
            == "  ✓ Rewound everything since the session began (08:00): 1 file · x")
    }

    @Test func theListIsNewestFirst() {
        #expect(screen.lines(.listed([Self.turn(1, files: 1, names: ["x"]), Self.turn(2, files: 2, names: ["y", "z"])])) == [
            "  08:00  1  turn  1 file · x",
            "  08:00  2  turn  2 files · y, z",
            "  → rv undo  rewinds 1, the newest",
        ])
    }

    @Test func guestNamesAreMadeSafeForTheTerminal() {
        let line = screen.lines(.undone(Self.turn(1, files: 1, names: ["evil\u{1b}[2Jname"]), setAside: nil))[0]
        #expect(line.contains("\u{1b}") == false)
    }

    @Test func exitCodes() {
        #expect(UndoTurnScreen.exitStatus(.undone(Self.turn(1, files: 1, names: []), setAside: nil)) == 0)
        #expect(UndoTurnScreen.exitStatus(.listed([Self.turn(1, files: 1, names: [])])) == 0)
        #expect(UndoTurnScreen.exitStatus(.listed([])) == 2)
        #expect(UndoTurnScreen.exitStatus(.nothing) == 2)
        #expect(UndoTurnScreen.exitStatus(.notRunning) == 1)
        #expect(UndoTurnScreen.exitStatus(.failed("x")) == 1)
        #expect(screen.lines(.failed("boom")) == ["  ✕ Not rewound: boom."])
    }

    /// A holder socket with no agent behind it: rv undo shows rv's copies
    /// rather than hide them behind "no agent runs".
    @Test func noAgentRunningFallsBackToTheCopies() {
        #expect(UndoTurns.fallsBackToCopies(.notRunning, seat: nil))
        #expect(UndoTurns.fallsBackToCopies(.notRunning, seat: "codex-1") == false)
        #expect(UndoTurns.fallsBackToCopies(.nothing, seat: nil) == false)
        #expect(UndoTurns.fallsBackToCopies(.failed("x"), seat: nil) == false)
    }
}
