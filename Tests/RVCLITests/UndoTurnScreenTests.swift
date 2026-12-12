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
            "◆ rv undo the last turn · 08:00",
            "✓ Rewound 5 files a.swift, b.swift, c.swift +2",
            "  Changed since then: 1 file, kept in the box's turn record.",
            "",
            "> Again goes one more turn back: rv undo",
        ])
        #expect(screen.lines(.undone(Self.turn(1, files: 1, names: ["x"], kind: .start), setAside: nil)).first
            == "◆ rv undo everything since the session began · 08:00")
    }

    /// The approved screen: the header, the ✓ line with the rewind's time,
    /// a blank line, then how to go one more turn back.
    @Test func aRewindEndsWithItsTime() {
        #expect(screen.lines(.undone(Self.turn(1, files: 3, names: ["clock.ts", "clock.spec.ts"]), setAside: nil), seconds: 0.42) == [
            "◆ rv undo the last turn · 08:00",
            "✓ Rewound 3 files clock.ts, clock.spec.ts +1 [0.4s]",
            "",
            "> Again goes one more turn back: rv undo",
        ])
        let colour = Palette(for: ColorCapability(colorsEnabled: true))
        let painted = UndoTurnScreen(base: UndoScreen(palette: colour, home: "/Users/chris"))
            .lines(.undone(Self.turn(1, files: 1, names: ["x"]), setAside: nil), seconds: 0.4)
        #expect(painted[1] == colour.allow + "✓" + colour.reset + " Rewound 1 file " + colour.silver + "x" + colour.reset
            + " " + colour.silver + "[0.4s]" + colour.reset)
        #expect(painted[3].hasSuffix(colour.command + "rv undo" + colour.reset))
    }

    @Test func theListIsNewestFirst() {
        #expect(screen.lines(.listed([Self.turn(1, files: 1, names: ["x"]), Self.turn(2, files: 2, names: ["y", "z"])])) == [
            "  08:00  1  turn  1 file · x",
            "  08:00  2  turn  2 files · y, z",
            "",
            "> Rewind the newest: rv undo",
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
        #expect(screen.lines(.failed("boom")) == ["✕ Not rewound: boom."])
        #expect(screen.lines(.nothing) == ["◆ rv undo no turn to rewind in this box: it is where the record starts"])
        #expect(screen.needsTerminal() == ["Rewinding a turn is the person's call, at a terminal.", "> rv undo"])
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
