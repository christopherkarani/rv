import Foundation
import RVIsolation
import RVTheme
import Testing
@testable import RVCLI

/// The words of a box's end, as the approved mockup shows them
/// (https://claude.ai/artifact/7NyppkMJERatHaotk7V9W5).
@Suite("A box's end: receipt, who's still here, rv box done, rv undo")
struct BoxEndRenderTests {
    static let ink = Ink(colorOffPalette)
    static let start = Date(timeIntervalSince1970: 1_766_000_000)

    static func record(files: Int, added: Int = 0, removed: Int = 0, minutes: Double = 18, held: [String] = [],
                       yours: [String] = []) -> BoxLandingRecord {
        BoxLandingRecord(
            project: "/Users/chris/rv_test", agent: "codex", startedAt: start,
            landedAt: start.addingTimeInterval(minutes * 60), files: files, linesAdded: added, linesRemoved: removed,
            by: .you, undo: "/t", held: held, heldIn: held.isEmpty ? nil : "/t2", yours: yours, seen: true)
    }

    @Test("the receipt: what changed, where it landed, what came back, the ways back")
    func receipt() {
        let text = BoxEndRender.receipt(.init(
            agent: "codex", record: Self.record(files: 4, added: 61, removed: 12), place: "~/rv_test",
            tokens: 46_612, memoryMiB: 2048, resume: "rv codex resume 01a28ba6"), ink: Self.ink)
        #expect(text == """
            ✓ rv codex · changed 4 files +61 −12 · 18 min
              landed in ~/rv_test · box stopped, 2.0 GB back · 46.6k tokens
              rv undo takes it back · rv codex resume 01a28ba6 picks up the chat

            """)
    }

    @Test("a landing that stopped partway says where it put what it held")
    func setAside() {
        let trash = BoxTrashEntry(path: "/config/box-trash/1", trashedAt: Self.start)
        let line = "What rv set aside is in /config/box-trash/1."
        for outcome: BoxLanding.Outcome in [
            .stillRunning(1, trash: trash), .replaced(["a"], trash: trash), .unreadable("/p", trash: trash),
        ] {
            #expect(BoxEndRender.failure(outcome, project: "/p")?.contains(line) == true, "\(outcome)")
        }
        #expect(BoxEndRender.failure(.stillRunning(1, trash: nil), project: "/p") == nil)
        #expect(BoxEndRender.failure(.replaced(["a"], trash: nil), project: "/p")?.contains("set aside is in") == false)
    }

    @Test("nothing changed is one line")
    func nothingChanged() {
        let text = BoxEndRender.receipt(.init(
            agent: "claude", record: Self.record(files: 0, minutes: 6), place: "~/rv_test", tokens: nil,
            memoryMiB: 2048, resume: nil), ink: Self.ink)
        #expect(text == "✓ rv claude · nothing changed · 6 min · box stopped, 2.0 GB back\n")
    }

    /// `rv usage`: the run's cost on the one line (build 25: it was missing).
    @Test func nothingChangedStillSaysWhatTheRunCost() {
        var receipt = BoxEndRender.Receipt(
            agent: "claude", record: Self.record(files: 0, minutes: 6), place: "~/rv_test", tokens: nil,
            memoryMiB: 2048, resume: nil)
        receipt.spend = "≈ $0.19"
        #expect(BoxEndRender.receipt(receipt, ink: Self.ink)
            == "✓ rv claude · nothing changed · 6 min · box stopped, 2.0 GB back · ≈ $0.19\n")
    }

    @Test("held and both-edited files say so under the receipt")
    func heldAndYours() {
        let text = BoxEndRender.receipt(.init(
            agent: "codex", record: Self.record(files: 2, held: [".git/hooks/pre-commit"], yours: ["notes.md"]),
            place: "~/rv_test", tokens: nil, memoryMiB: nil, resume: nil), ink: Self.ink)
        #expect(text.contains("◐ notes.md you changed it too · yours stays, codex's is beside it"))
        #expect(text.contains("◐ .git/hooks/pre-commit would run on \(BoxEndRender.yourMachine) · held in rv's trash"))
        #expect(text.contains("landed in ~/rv_test · box stopped\n"))
    }

    @Test("work that stayed in the box is named, even when nothing else came home")
    func whatStaysInTheBox() throws {
        var record = Self.record(files: 0, minutes: 6)
        record.leftInBox = true
        record.checkouts = [".worktrees/fix"]
        let nothing = BoxEndRender.receipt(.init(
            agent: "claude", record: record, place: "~/rv_test", tokens: nil, memoryMiB: nil, resume: nil), ink: Self.ink)
        #expect(nothing == """
            ✓ rv claude · nothing changed · 6 min · box stopped
              ◐ some of the agent's edits are still in the box · its next start keeps them
              ◐ .worktrees/fix/ a git worktree · its commits come home, its uncommitted files stay in the box

            """)
        let away = BoxEndRender.bareBlock(
            running: [], away: [record], home: nil, timeZone: try #require(TimeZone(identifier: "UTC")), ink: Self.ink)
        #expect(away.contains("    ◐ some of the agent's edits are still in the box · its next start keeps them"))
        record.files = 2
        let landed = BoxEndRender.receipt(.init(
            agent: "claude", record: record, place: "~/rv_test", tokens: nil, memoryMiB: nil, resume: nil), ink: Self.ink)
        #expect(landed.contains("some of the agent's edits are still in the box"))
        #expect(landed.contains("◐ .worktrees/fix/ a git worktree"))
        #expect(BoxEndRender.receipt(.init(
            agent: "claude", record: Self.record(files: 2), place: "~/rv_test", tokens: nil, memoryMiB: nil, resume: nil),
            ink: Self.ink).contains("in the box") == false)
    }

    @Test("rv's review rules are held as rules, not as something that runs")
    func heldReviewRules() {
        let text = BoxEndRender.receipt(.init(
            agent: "claude", record: Self.record(files: 2, held: [".rv/review.md"], yours: []),
            place: "~/rv_test", tokens: nil, memoryMiB: nil, resume: nil), ink: Self.ink)
        #expect(text.contains("◐ .rv/review.md would change what rv review checks · held in rv's trash"))
        #expect(BoxEndRender.heldWhat(".rv/review.md") == "would change what rv review checks")
        #expect(BoxEndRender.heldWhat(".envrc") == "would run on \(BoxEndRender.yourMachine)")
    }

    @Test("another agent still in the box: named, with its terminal and time")
    func stillHere() {
        let text = BoxEndRender.stillHere(
            agent: "codex", seconds: 18 * 60,
            others: [.init(agent: "claude", place: "ttys004", seconds: 41 * 60)],
            resume: "rv codex resume 01a28ba6", ink: Self.ink)
        #expect(text == """
            ✓ rv codex · 18 min · its work waits in the box
            ◐ claude is still working here · ttys004 · 41 min
              everything lands and the box stops when claude exits
              end it now: rv box done · rv codex resume 01a28ba6 picks up the chat

            """)
    }

    @Test("rv box done names who is still working and asks once, Enter is yes")
    func endNowQuestion() {
        let text = BoxEndRender.endNowQuestion([.init(agent: "claude", place: "ttys004", seconds: 41 * 60)], ink: Self.ink)
        #expect(text == "◆ claude is still working in this box · ttys004 · 41 min\n  Stop it and bring everything home? [Y/n] ")
    }

    @Test("--all ends with a tick only when every box ended")
    func allEnded() {
        #expect(BoxEndRender.allEnded(2, files: 1, memoryMiB: 0, stillOpen: 0, ink: Self.ink) == "✓ 2 boxes ended · 1 file landed\n")
        #expect(BoxEndRender.allEnded(0, files: 0, memoryMiB: 0, stillOpen: 1, ink: Self.ink)
            == "✕ 0 boxes ended · 1 still open · 0 files landed\n")
    }

    @Test("bare rv: what's running, and what rv ended while you were away")
    func bareBlock() throws {
        var away = Self.record(files: 7)
        away.project = "/Users/chris/api"
        away.agent = "claude"
        away.by = .rv
        let utc = try #require(TimeZone(identifier: "UTC"))
        let lines = BoxEndRender.bareBlock(
            running: [.init(project: "/Users/chris/rv_test",
                            agents: [.init(agent: "claude", place: "ttys004", seconds: 41 * 60)], memoryMiB: 2048)],
            away: [away], home: "/Users/chris", timeZone: utc, ink: Self.ink)
        #expect(lines == [
            "Running",
            "  ~/rv_test   claude · ttys004 · 41 min   2.0 GB",
            "  end one: cd there && rv box done · end all: rv box done --all",
            "",
            "While you were away",
            "  ✓ claude in ~/api ended and rv closed its box · 19:51",
            "    landed 7 files · box stopped · rv undo takes it back",
        ])
    }

    @Test("bare rv: a box that closed without landing says where its work is")
    func bareBlockKeptWork() {
        var record = Self.record(files: 0)
        record.stuck = "you changed notes.md too"
        func lines() -> [String] {
            BoxEndRender.bareBlock(running: [], away: [record], home: "/Users/chris", ink: Self.ink)
        }
        #expect(lines() == [
            "While you were away",
            "  ◐ ~/rv_test is still open · you changed notes.md too",
            "    look: cd there && rv box done",
        ])
        record.keptIn = "/Users/chris/.config/rv/boxes/ab/kept-1"
        #expect(lines() == [
            "While you were away",
            "  ◐ ~/rv_test's box closed, and none of its work landed · you changed notes.md too",
            "    it is kept in ~/.config/rv/boxes/ab/kept-1",
        ])
    }

    @Test("a refused close: the disk image of a Mac box, the folder of a Linux one")
    func refusedCloseSaysWhereTheWorkIs() {
        let refusal = BoxCloseRefusal(reason: "you changed notes.md too", retainedImage: "/k/kept-1")
        let folder = BoxDoneRender.closeRefused(refusal, trash: nil, .copy)
        #expect(folder.contains("The box's work is in /k/kept-1\n") && folder.contains("rm -r /k/kept-1"))
        #expect(folder.contains("disk image") == false && folder.contains("hdiutil") == false)
        #expect(BoxDoneRender.closeRefused(refusal, trash: nil, .volume).contains("hdiutil"))
    }

    @Test("rv undo for a landing: what landed, then the question")
    func undoQuestion() {
        let record = Self.record(files: 2)
        let text = BoxEndRender.undoQuestion(
            record, files: ["a.txt", "b.txt"], place: "~/rv_test", now: record.landedAt.addingTimeInterval(180),
            ink: Self.ink)
        #expect(text == "◆ rv codex landed 2 files in ~/rv_test · 3 min ago\n  a.txt\n  b.txt\n  Put them back as they were? [Y/n] ")
    }

    @Test("numbers: times, tokens, memory")
    func numbers() {
        #expect(BoxEndRender.duration(6) == "6 s")
        #expect(BoxEndRender.duration(18 * 60) == "18 min")
        #expect(BoxEndRender.duration(3 * 3600) == "3 h")
        #expect(BoxEndRender.duration(2 * 3600 + 5 * 60) == "2 h 5 min")
        #expect(BoxEndRender.tokens(812) == "812 tokens")
        #expect(BoxEndRender.tokens(46_612) == "46.6k tokens")
        #expect(BoxEndRender.tokens(12_000) == "12k tokens")
        #expect(BoxEndRender.tokens(1_234_567) == "1.2M tokens")
        #expect(BoxEndRender.memory(2048) == "2.0 GB")
        #expect(BoxEndRender.memory(4096) == "4.0 GB")
        // As Activity Monitor and `footprint` count it.
        #expect(BoxEndRender.memory(562) == "562 MB")
        #expect(BoxEndRender.memory(1081) == "1.1 GB")
    }

    @Test("the Ready row names the agents already in the box")
    func sharing() {
        #expect(BoxStartLine.sharing(others: [], branch: nil) == nil)
        #expect(BoxStartLine.sharing(others: ["claude"], branch: nil) == "with claude, same files")
        #expect(BoxStartLine.sharing(others: ["claude"], branch: "rv/codex-1") == "with claude · own branch rv/codex-1")
    }
}

@Suite("Box end: an agent that fails at start")
struct BoxEndFailedStartTests {
    @Test("a fast error exit with nothing changed is ✕, not ✓ (build 9: Claude EPERM after 2 s)")
    func failedStart() {
        let record = BoxEndRenderTests.record(files: 0, minutes: 2.0 / 60)
        var receipt = BoxEndRender.Receipt(
            agent: "claude", record: record, place: "~/rv_test", tokens: nil, memoryMiB: nil, resume: nil)
        let ink = Ink(colorOffPalette)
        #expect(BoxEndRender.receipt(receipt, ink: ink) == "✓ rv claude · nothing changed · 2 s · box stopped\n")
        receipt.exitStatus = 1
        #expect(BoxEndRender.receipt(receipt, ink: ink) == """
            ✕ rv claude · ended with an error after 2 s · its words are above
              nothing changed · box stopped

            """)
    }

    @Test("a late error exit with nothing changed is ✕ too (build 19: Codex 401 after 41 s); Ctrl-C is not an error")
    func lateError() {
        let record = BoxEndRenderTests.record(files: 0, minutes: 41.0 / 60)
        var receipt = BoxEndRender.Receipt(
            agent: "codex", record: record, place: "~/qa-b19", tokens: nil, memoryMiB: nil, resume: nil)
        let ink = Ink(colorOffPalette)
        receipt.exitStatus = 1
        #expect(BoxEndRender.receipt(receipt, ink: ink).hasPrefix("✕ rv codex · ended with an error after 41 s"))
        receipt.exitStatus = 130
        #expect(BoxEndRender.receipt(receipt, ink: ink) == "✓ rv codex · nothing changed · 41 s · box stopped\n")
    }
}
