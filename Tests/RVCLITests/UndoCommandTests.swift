import ArgumentParser
import Foundation
import RVTheme
import Testing
@testable import RVCLI
@testable import RVUndo

/// `rv undo`'s words: the v3 "Kept a copy first" frame.
@Suite("rv undo screen")
struct UndoCommandTests {
    static let utc = TimeZone(identifier: "UTC")!
    static let at = Date(timeIntervalSince1970: 1_800_000_000 - 8 * 3600 + 14 * 3600 + 3 * 60)

    static func manifest(_ kind: UndoManifest.Kind, tally: UndoTally, notes: [String] = []) -> UndoManifest {
        UndoManifest(
            schema: 1, id: "20270115-140300-abcd", createdAt: at, host: "claude",
            command: "git reset --hard origin/main", reason: .unlocked, repoRoot: "/Users/chris/code/app", kind: kind,
            git: kind == .git ? .init(head: "9f2c1e0aaaa", stash: "abc") : nil,
            paths: [], tally: tally, notes: notes)
    }

    static func moment(_ kind: UndoManifest.Kind, tally: UndoTally, notes: [String] = []) -> UndoMoment {
        UndoMoment.all(in: [manifest(kind, tally: tally, notes: notes)])[0]
    }

    var screen: UndoScreen {
        var screen = UndoScreen(palette: colorOffPalette, home: "/Users/chris")
        screen.timeZone = Self.utc
        return screen
    }

    /// A git copy as the keeper writes it: files and the bytes handed to
    /// git, no line count (no diff runs in rvd).
    @Test("a kept reset reads as the frame")
    func gitSummary() {
        var tally = UndoTally()
        tally.files = 14
        tally.bytes = 86 * 1024
        tally.lines = nil
        #expect(screen.summary(Self.moment(.git, tally: tally)) == [
            "",
            "  14:03  claude  git reset --hard origin/main   unlocked",
            "         ◆ rv kept a copy first: 14 files · 86 KB",
            "",
        ])
        #expect(screen.question(repository: "/Users/chris/code/app") == "  Restore into ~/code/app?  [y/N] ")
        #expect(screen.restored(.branch("rv/restore-1403"), store: UndoStore(root: URL(fileURLWithPath: "/s")),
                                manifest: Self.manifest(.git, tally: tally))
            == ["✓ Back, on branch rv/restore-1403. Nothing was overwritten."])
        #expect(screen.restored(.branchBeside("rv/restore-1403"), store: UndoStore(root: URL(fileURLWithPath: "/s")),
                                manifest: Self.manifest(.git, tally: UndoTally()))
            == ["✓ Back, as branch rv/restore-1403. You're on the branch you were on, unsaved work and all."])
    }

    @Test("a skipped copy says why")
    func skipped() {
        let lines = screen.summary(Self.moment(.skipped, tally: UndoTally(), notes: [UndoSkip.tooBig(bytes: 300 << 20).note]))
        #expect(lines[2] == "         ◆ rv kept no copy.")
        #expect(lines[3] == "         Too big to keep a copy (300 MB; the limit is 256 MB).")
    }

    @Test("files put back, and what was already there")
    func files() {
        let store = UndoStore(root: URL(fileURLWithPath: "/Users/chris/.config/rv/undo"))
        let manifest = Self.manifest(.files, tally: UndoTally())
        #expect(screen.restored(.files(restored: 3, leftInPlace: ["build"]), store: store, manifest: manifest) == [
            "✓ Back, 3 files. Nothing was overwritten.",
            "  Already there, so left alone: build.",
            "  Their copy is in ~/.config/rv/undo/20270115-140300-abcd/data.",
        ])
        #expect(screen.restored(.files(restored: 0, leftInPlace: []), store: store, manifest: manifest)
            == ["✓ Every file is as it was. Nothing to put back."])
    }

    @Test("files written over go back, and the agent's version is named")
    func swapped() {
        let store = UndoStore(root: URL(fileURLWithPath: "/s"))
        let manifest = Self.manifest(.files, tally: UndoTally())
        let one = [UndoPutBack(path: "src/main.py", beside: "main.py.from-agent")]
        #expect(screen.restored(.files(restored: 1, leftInPlace: [], swapped: one), store: store, manifest: manifest) == [
            "✓ Back, 1 file. Nothing was overwritten.", "  The agent's version is src/main.py.from-agent.",
        ])
        let short = [UndoPutBack(path: "x", beside: "x.from-agent")]
        #expect(screen.restored(.files(restored: 1, leftInPlace: [], swapped: short), store: store, manifest: manifest)[1]
            == "  The agent's version is x.from-agent.")
        let many = (1...8).map { UndoPutBack(path: "f\($0)", beside: "f\($0).from-agent") }
        #expect(screen.restored(.files(restored: 8, leftInPlace: [], swapped: many), store: store, manifest: manifest)[1]
            == "  The agent's versions are f1.from-agent, f2.from-agent, f3.from-agent, f4.from-agent, "
                + "f5.from-agent, f6.from-agent and 2 more.")
    }

    @Test("one command's copies are one moment: listed once, with all their files")
    func oneMoment() {
        var tracked = Self.manifest(.git, tally: UndoTally())
        var files = Self.manifest(.files, tally: UndoTally())
        var other = Self.manifest(.files, tally: UndoTally())
        tracked.tally.files = 2
        tracked.call = "c1"
        files.id = "20270115-140300-beef"
        files.tally.files = 3
        files.paths = ["notes.txt"]
        files.notes = ["Not copied: .env is a secrets file."]
        files.call = "c1"
        other.id = "20270115-140200-beef"
        let moments = UndoMoment.all(in: [files, tracked, other])
        #expect(moments.map { $0.copies.map(\.id) } == [[tracked.id, files.id], [other.id]])
        #expect(screen.list(moments)[0].hasSuffix("5 files   \(tracked.id)"))
        #expect(screen.summary(moments[0])[3] == "         Not copied: .env is a secrets file.")
        #expect(screen.pickerItems(moments, now: Self.at)[0].search.hasSuffix(" notes.txt"))
        #expect(screen.preview(moments[0]) == ["  ↶ notes.txt"])
    }

    @Test("text from the manifest cannot drive the terminal: controls and bidi marks are dropped")
    func manifestTextIsPlain() {
        var manifest = Self.manifest(.skipped, tally: UndoTally(), notes: ["Too big\u{1B}[2J\u{9B}31m"])
        manifest.command = "rm -rf \u{202E}txt.exe\u{2066}\u{200B}\nbuild\r"
        manifest.host = "claude\u{07}"
        let moments = UndoMoment.all(in: [manifest])
        let lines = screen.summary(moments[0])
        #expect(lines[1] == "  14:03  claude  rm -rf txt.exebuild   unlocked")
        #expect(lines[3] == "         Too big[2J31m")
        #expect(screen.list(moments) == ["  14:03  claude  rm -rf txt.exebuild   no copy   20270115-140300-abcd"])
        #expect(screen.restored(.files(restored: 1, leftInPlace: ["a\u{1B}]0;x\u{07}b"]), store: UndoStore(root: URL(fileURLWithPath: "/s")),
                                manifest: manifest)[1] == "  Already there, so left alone: a]0;xb.")
    }

    @Test("an id no copy has says so and fails")
    func unknownID() async throws {
        let home = try isolatedHome()
        await #expect(throws: ExitCode(1)) {
            try await withCLIProcess(home: home) { try await Undo.parse(["wrong-id"]).run() }
        }
        #expect(UndoScreen(palette: colorOffPalette, home: "/Users/chris").unknown("wrong\u{1B}[2J-id")
            == ["✕ No copy kept here has the id wrong[2J-id. Nothing changed.", "> Every copy, with its id: rv undo --list"])
    }

    @Test("an agent without a terminal is sent to the person")
    func needsTerminal() {
        #expect(screen.needsTerminal() == ["Restoring is the person's call, at a terminal.", "> rv undo"])
        #expect(screen.none(repository: "/Users/chris/code/app")
            == ["◆ rv undo nothing kept for ~/code/app in the last 7 days"])
        #expect(screen.none(repository: nil) == ["◆ rv undo nothing kept here in the last 7 days"])
    }

    /// rv ink: the restore ends with its time; in colour `◆ rv undo` is
    /// bold and the rest of the nothing-kept line grey.
    @Test("a restore ends with its time, and the inks are rv ink")
    func restoreTimeAndInk() {
        let store = UndoStore(root: URL(fileURLWithPath: "/s"))
        #expect(screen.restored(.files(restored: 14, leftInPlace: []), store: store,
                                manifest: Self.manifest(.files, tally: UndoTally()), seconds: 0.31)
            == ["✓ Back, 14 files. Nothing was overwritten. [0.3s]"])
        let colour = Palette(for: ColorCapability(colorsEnabled: true))
        let painted = UndoScreen(palette: colour, home: "/Users/chris").none(repository: "/Users/chris/code/app")
        #expect(painted == [colour.fact + "◆ rv undo" + colour.reset + colour.silver
            + " nothing kept for ~/code/app in the last 7 days" + colour.reset])
    }

    /// The bold look's picker rows: age, agent, command, what came back;
    /// the files that come back under the list. Colour off, no ink at all.
    @Test("the picker shows each moment and the files that come back")
    func pickerRows() {
        var files = Self.manifest(.files, tally: UndoTally())
        files.command = "rm -rf src/legacy"
        files.tally.files = 12
        files.paths = (1...8).map { "src/legacy/f\($0).swift" }
        var older = Self.manifest(.skipped, tally: UndoTally(), notes: ["Too big to keep a copy."])
        older.host = "codex"
        older.id = "20270115-140200-abcd"
        let items = screen.pickerItems(UndoMoment.all(in: [files, older]), now: Self.at.addingTimeInterval(240))
        #expect(items.map(\.row) == [
            "4m   claude   rm -rf src/legacy              12 files",
            "4m   codex    git reset --hard origin/main   no copy",
        ])
        #expect(items[0].preview == [
            "  ↶ src/legacy/f1.swift", "  ↶ src/legacy/f2.swift", "  ↶ src/legacy/f3.swift",
            "  ↶ src/legacy/f4.swift", "  ↶ src/legacy/f5.swift", "  ↶ src/legacy/f6.swift", "  + 2 more",
        ])
        #expect(items[1].preview == ["  Too big to keep a copy."])
        #expect(screen.pickerHeader(width: 80) == "rv undo · pick a moment · ↑↓ move  ⏎ rewind  esc")
        let colour = UndoScreen(palette: Palette(for: ColorCapability(colorsEnabled: true)), home: "/Users/chris")
        #expect(colour.pickerHeader(width: 80).contains(" rv "))
    }

    /// No picker (a pipe, an agent): never a question, the list and the
    /// exact command that restores one.
    @Test("without a terminal, several moments list with the command to type")
    func needsTerminalWithSeveral() {
        var newer = Self.manifest(.files, tally: UndoTally())
        newer.id = "20270115-150000-beef"
        let lines = screen.needsTerminal(others: UndoMoment.all(in: [newer, Self.manifest(.git, tally: UndoTally())]))
        #expect(lines.first == "Restoring is the person's call, at a terminal.")
        #expect(lines.last == "> Restore one, in your terminal: rv undo 20270115-150000-beef")
        #expect(lines.contains { $0.hasSuffix("20270115-140300-abcd") })
    }
}
