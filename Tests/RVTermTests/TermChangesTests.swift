import Foundation
import RVHistory
import Testing
@testable import RVTerm

/// `c` changes, `u` on a file, `U` rewind and `r` redo: what rv term asks
/// the box for, in order, and what it draws. The box itself is the
/// command's (TermBoxCalls); here it answers by hand.
@Suite("rv term changes and rewind")
struct TermChangesTests {
    static let now = TermRunTests.now
    static let calendar = TermRunTests.calendar
    static let project = "/Users/chris/code/app"
    static let files = [TermChangedFile(name: "index.html", added: 12, removed: 0),
                        TermChangedFile(name: "app.js", added: 18, removed: 2),
                        TermChangedFile(name: "logo.png", added: nil, removed: nil)]

    static func onRun() -> TermState {
        var state = TermRunTests.busyRun()
        state.canAnswer = true
        _ = state.press(.enter, width: 80)
        return state
    }

    @Test func changesAskForTheListThenTheFirstFilesDiff() {
        var state = Self.onRun()
        _ = state.press(.character("c"), width: 80)
        #expect(state.takeBoxCall() == .stat(project: Self.project, span: .now))
        state.applyStat(Self.files, total: 3)
        #expect(state.takeBoxCall() == .diff(project: Self.project, span: .now, path: "index.html"))
        state.applyDiff(["diff --git a/index.html b/index.html", "@@ -1,2 +1,3 @@", " <h1>Pokédex</h1>",
                         "+<input id=\"q\">\u{1B}[31m"], cut: false, for: "index.html")
        #expect(state.changes?.diff?.last == "+<input id=\"q\"> [31m", "escapes never reach the terminal")
        _ = state.press(.down, width: 80)
        #expect(state.takeBoxCall() == .diff(project: Self.project, span: .now, path: "app.js"))
        _ = state.press(.right, width: 80)
        #expect(state.takeBoxCall() == .stat(project: Self.project, span: .turn(back: 1)))
        #expect(state.changes?.files == nil)
        _ = state.press(.navigation(.escape), width: 80)
        #expect(state.changes == nil)
        #expect(state.openRun == "cc8a1", "esc goes back to the run page")
    }

    @Test func takingAFileBackAsksFirstAndOnlyForATurn() {
        var state = Self.onRun()
        _ = state.press(.changes, width: 80)
        _ = state.takeBoxCall()
        state.applyStat(Self.files, total: 3)
        _ = state.takeBoxCall()
        _ = state.press(.undo, width: 80)
        #expect(state.changes?.confirming == false)
        #expect(state.message?.text.contains("Pick a turn") == true)
        _ = state.press(.right, width: 80)
        _ = state.takeBoxCall()
        state.applyStat(Self.files, total: 3)
        _ = state.takeBoxCall()
        _ = state.press(.down, width: 80)
        _ = state.takeBoxCall()
        _ = state.press(.undo, width: 80)
        #expect(state.changes?.confirming == true)
        #expect(state.takeBoxCall() == nil, "nothing runs before the yes")
        _ = state.press(.character("y"), width: 80)
        #expect(state.takeBoxCall() == .restore(project: Self.project, back: 1, path: "app.js"))
        state.finishRestore(ok: true, line: "app.js taken back", path: "app.js")
        #expect(state.changes?.files?[1].takenBack == true)
    }

    @Test func escInsteadOfYesTakesNothingBack() {
        var state = Self.onRun()
        _ = state.press(.changes, width: 80)
        _ = state.takeBoxCall()
        _ = state.press(.right, width: 80)
        _ = state.takeBoxCall()
        state.applyStat(Self.files, total: 3)
        _ = state.takeBoxCall()
        _ = state.press(.undo, width: 80)
        _ = state.press(.navigation(.escape), width: 80)
        #expect(state.takeBoxCall() == nil)
        #expect(state.changes != nil, "esc answers the question; the page stays")
    }

    @Test func rewindPreviewsEachTurnAndRunsOnlyOnEnter() {
        var state = Self.onRun()
        _ = state.press(.character("U"), width: 80)
        #expect(state.takeBoxCall() == .turns(project: Self.project))
        state.applyTurns([TermRewindTurn(back: 1, ended: Self.now.addingTimeInterval(-60), files: 3, names: ["a"]),
                          TermRewindTurn(back: 2, ended: Self.now.addingTimeInterval(-600), files: 1, names: ["b"]),
                          TermRewindTurn(back: 3, ended: Self.now.addingTimeInterval(-900), files: 4, names: [], start: true)])
        #expect(state.takeBoxCall() == .preview(project: Self.project, back: 1))
        _ = state.press(.down, width: 80)
        #expect(state.takeBoxCall() == .preview(project: Self.project, back: 2))
        _ = state.press(.enter, width: 80)
        #expect(state.takeBoxCall() == nil, "no rewind before its preview is on screen")
        state.applyPreview(TermRewindPreview(back: 2, turnsBack: 1, files: [Self.files[1]], total: 1))
        _ = state.press(.enter, width: 80)
        #expect(state.takeBoxCall() == .rewind(project: Self.project, back: 2))
        state.finishRewind(ok: true, line: "Rewound 1 turn · 1 file back · r brings them back")
        #expect(state.rewind == nil)
        _ = state.press(.character("r"), width: 80)
        #expect(state.takeBoxCall() == .redo(project: Self.project))
    }

    @Test func offTheOwnersTerminalRewindShowsTheCommand() {
        var state = Self.onRun()
        state.canAnswer = false
        _ = state.press(.rewind, width: 80)
        #expect(state.takeBoxCall() == nil)
        #expect(state.message?.command == "cd /Users/chris/code/app && rv undo --list")
    }

    @Test func aStoppedBoxSaysSoInsteadOfAsking() {
        var state = TermPaletteTests.finished()
        state.canAnswer = true
        _ = state.press(.changes, width: 80)
        #expect(state.takeBoxCall() == nil)
        #expect(state.message?.text.contains("asleep") == true)
    }

    @Test func rowsPopInOneAfterAnother() {
        var state = Self.onRun()
        _ = state.press(.changes, width: 80)
        _ = state.takeBoxCall()
        state.applyStat(Self.files, total: 3)
        #expect(state.pop(0, arrived: state.changes?.arrived) == .lit)
        #expect(state.pop(2, arrived: state.changes?.arrived) == .hidden)
        #expect(state.animating)
        state.tick(Self.now.addingTimeInterval(2))
        #expect(state.pop(2, arrived: state.changes?.arrived) == .settled)
    }

    @Test func pagesFitAt80x24AndWide() {
        var state = Self.onRun()
        _ = state.press(.changes, width: 80)
        _ = state.takeBoxCall()
        _ = state.press(.right, width: 80)
        _ = state.takeBoxCall()
        state.applyStat(Self.files, total: 3)
        _ = state.takeBoxCall()
        state.applyDiff(["@@ -1 +1,2 @@", " <h1>Pokédex</h1>", "+<input id=\"q\">"], cut: false, for: "index.html")
        state.tick(Self.now.addingTimeInterval(2))
        for (width, height) in [(80, 24), (132, 34)] {
            let lines = TermRunTests.text(state, width: width, height: height)
            #expect(lines.allSatisfy { $0.count <= width })
            #expect(lines.contains { $0.contains("the newest turn") })
            #expect(lines.contains { $0.contains("› index.html") && $0.contains("+12") })
            #expect(lines.contains { $0.contains("logo.png") && $0.contains("binary") })
            #expect(lines.contains { $0.contains("+<input id=\"q\">") })
            #expect(lines.last?.contains("u take back file") == true)
        }
        _ = state.press(.navigation(.escape), width: 80)
        _ = state.press(.rewind, width: 80)
        _ = state.takeBoxCall()
        state.applyTurns([TermRewindTurn(back: 1, ended: Self.now.addingTimeInterval(-60), files: 3, names: ["a"]),
                          TermRewindTurn(back: 2, ended: Self.now.addingTimeInterval(-600), files: 1, names: ["b"])])
        _ = state.takeBoxCall()
        state.applyPreview(TermRewindPreview(back: 1, turnsBack: 0, files: [Self.files[0]], total: 1))
        state.tick(Self.now.addingTimeInterval(4))
        for (width, height) in [(80, 24), (132, 34)] {
            let lines = TermRunTests.text(state, width: width, height: height)
            #expect(lines.allSatisfy { $0.count <= width })
            #expect(lines.contains { $0.contains("Rewind to which turn?") })
            #expect(lines.contains { $0.contains("› end of the newest turn") })
            #expect(lines.contains { $0.contains("end of 2 turns back") })
            #expect(lines.contains { $0.contains("Takes back the changes since 1 file") })
        }
    }

    @Test func aDoesNothingOnTheChangesPage() {
        var state = Self.onRun()
        _ = state.press(.changes, width: 80)
        _ = state.takeBoxCall()
        state.applyStat(Self.files, total: 3)
        _ = state.takeBoxCall()
        _ = state.press(.character("a"), width: 80)
        #expect(state.takeBoxCall() == nil)
        #expect(state.changes != nil, "the page stays")
    }

    @Test func aBoxThatDoesNotAnswerThePreviewSaysSoAndEnterAsksAgain() {
        var state = Self.onRun()
        _ = state.press(.rewind, width: 80)
        _ = state.takeBoxCall()
        state.applyTurns([TermRewindTurn(back: 1, ended: Self.now.addingTimeInterval(-60), files: 3, names: ["a"])])
        _ = state.takeBoxCall()
        state.applyPreview(nil)
        state.tick(Self.now.addingTimeInterval(600))
        #expect(!state.popping, "nothing spins for an answer that will not come")
        for width in [80, 132] {
            let lines = TermRunTests.text(state, width: width)
            #expect(lines.contains { $0.contains("The box did not answer") })
            #expect(!lines.contains { $0.contains("asking what goes back") })
        }
        _ = state.press(.enter, width: 80)
        #expect(state.takeBoxCall() == .preview(project: Self.project, back: 1), "asks again, never rewinds blind")
        #expect(state.popping)
    }

    @Test func theDiffKeepsEditedLinesThatLookLikeHeaders() {
        let hunk = ["@@ -1,2 +1,2 @@", "--- keep: audit", "-drop me", "+select 2;", "+++ more"]
        #expect(TermChangesScreen.shown(["diff --git a/q.sql b/q.sql", "index 1..2 100644", "--- a/q.sql", "+++ b/q.sql"] + hunk) == hunk)
        #expect(TermChangesScreen.shown(hunk + ["diff --git a/b b/b", "--- a/b", "+++ b/b", "@@ -1 +1 @@", "+x"])
            == hunk + ["@@ -1 +1 @@", "+x"])
    }
}
