import Foundation
import RVIsolation
import RVTerm
import RVTheme
import Testing
@testable import RVCLI

/// The list as approved on 22 Dec 2026
/// (https://claude.ai/artifact/X1LFCMGJ3EQYcYY88D4Cpc).
enum BoxListSamples {
    /// Tuesday 22 December 2026, 07:30 UTC.
    static let now = Date(timeIntervalSince1970: 1_797_924_600)
    static let home = "/Users/chris"
    static let id = UUID()
    static let test1 = "/private/tmp/rv-containment-F25E10FB-68F9-443F-82FF-F7F51D20E86F/repo/ws"
    static let test2 = "/private/tmp/rv-containment-F65E029F-B211-4C5C-8B05-28EF059B7E95/repo/ws"

    static func working(_ folder: String, _ agent: String, _ step: String?, minutes: Double, memory: Int?) -> BoxListing {
        BoxListing(project: home + folder, workspace: id, state: .open, lastActive: now.addingTimeInterval(-minutes * 60),
                   walls: ["vm"], running: [.init(agent: agent, place: "ttys004", seconds: minutes * 60, step: step)],
                   runningNow: 1, memoryInUseMiB: memory)
    }

    static let leftBlocked = BoxListing(
        project: test1, workspace: id, state: .blocked, lastActive: now.addingTimeInterval(-3_600), block: .unsure)
    static let leftMount = StrandedBoxMount(folder: test2, device: "/dev/disk9s1", restoresOnStart: true)
    static let hidden = StrandedBoxMount(folder: home + "/shop", device: "/dev/disk7s1", restoresOnStart: true)
    static let lost = BoxListing(
        project: home + "/api", workspace: id, state: .blocked, lastActive: now.addingTimeInterval(-90_000),
        agents: [.init(agent: "codex", ordinal: 0, branch: nil, detached: false)], block: .lostDisk)

    static var busyBoxes: [BoxListing] {
        var api = working("/api", "pi", nil, minutes: 300, memory: 922)
        api.restingSince = now.addingTimeInterval(-40 * 60)
        return [
            BoxListing(project: home + "/notes", workspace: id, state: .unfinished,
                       lastActive: now.addingTimeInterval(-3 * 86_400),
                       agents: [.init(agent: "claude", ordinal: 0, branch: nil, detached: false)]),
            api,
            working("/CodingProjects/rv", "codex", "editing BoxListing.swift", minutes: 6, memory: 1_024),
            working("/shop", "claude", "npm test", minutes: 41, memory: 1_229),
            leftBlocked,
        ]
    }

    static var busy: [BoxRow] { BoxRows.rows(busyBoxes, stranded: [leftMount], now: now) }
    static var broken: [BoxRow] {
        BoxRows.rows([working("/notes", "claude", "reading README.md", minutes: 2, memory: 1_126), lost],
                     stranded: [hidden], now: now)
    }

    static func view(_ rows: [BoxRow], columns: Int = 80) -> BoxListView {
        BoxListView(rows: rows, home: home, now: now, timeZone: .gmt, columns: columns)
    }
}

@Suite("rv box list: the approved look")
struct BoxListViewTests {
    typealias S = BoxListSamples

    @Test("a busy day: working, resting, a box that didn't end, and one line for rv's own tests")
    func busyDay() {
        #expect(S.view(S.busy).text() == """
            ◆ rv box list · 2 working · 1 resting · 1 needs you · 3.1 GB

              ● ~/CodingProjects/rv  codex   editing BoxListing.swift    6 min   1.0 GB
              ● ~/shop               claude  npm test                   41 min   1.2 GB
              ☾ ~/api                pi      resting                    40 min   922 MB
              ◐ ~/notes              claude  didn't end on Saturday, work waiting
              ○ 2 leftovers          from rv's own tests, nothing of yours

              > rv box close ~/notes   lands its work

            """)
    }

    @Test("Chris's Mac on 22 Dec: two test leftovers are one grey line that says how to clear it")
    func onlyLeftovers() {
        let rows = BoxRows.rows([S.leftBlocked], stranded: [S.leftMount], now: S.now)
        #expect(rows.count == 1)
        #expect(S.view(rows).text() == """
            ◆ rv box list · nothing running

              ○ 2 leftovers   from rv's own tests, nothing of yours

              > rv box close   clears them
              > rv claude      starts a box in this folder

            """)
    }

    @Test("something broke: hidden files first, then the lost disk, then what works")
    func broke() {
        #expect(S.view(S.broken).text() == """
            ◆ rv box list · 1 working · 2 need you · 1.1 GB

              ✕ ~/shop        your files are hidden behind a dead box
              ✕ ~/api         lost its disk in a restart
              ● ~/notes       claude  reading README.md           2 min   1.1 GB

              > rv box close ~/shop   puts your files back

            """)
    }

    @Test("nothing on, and where boxes can't run")
    func empty() {
        #expect(S.view([]).text() == """
            ◆ rv box list · nothing running

              No boxes. Your folders are all as you left them.

              > rv claude   starts a box in this folder

            """)
        #expect(S.view([]).text(platformNote: "boxes run on macOS only today")
            == "◆ rv box list · no boxes · boxes run on macOS only today\n")
    }

    /// Chris, 23 Dec 2026: the address goes here and on the end line, never
    /// over the agent's screen.
    @Test("a box that serves on this Mac names its address under its row, plain too")
    func serving() {
        var shop = S.working("/shop", "claude", "npm run dev", minutes: 41, memory: 1_229)
        shop.ports = [4173]
        var api = S.working("/api", "pi", nil, minutes: 300, memory: 922)
        api.restingSince = S.now.addingTimeInterval(-40 * 60)
        api.ports = [3000, 5173]
        let rows = BoxRows.rows([shop, api], stranded: [], now: S.now)
        let wide = S.view(rows).text()
        #expect(wide.contains("""
              ● ~/shop        claude  npm run dev                41 min   1.2 GB
                              ↗ localhost:4173
              ☾ ~/api         pi      resting                    40 min   922 MB
                              ↗ localhost:3000, localhost:5173

            """))
        #expect(S.view(rows, columns: 44).text().contains(
            "  ● ~/shop                          41 min\n    claude · npm run dev            1.2 GB\n    ↗ localhost:4173\n"))
        let plain = S.view(rows).plain()
        #expect(plain.contains("claude, 41 min, 1.2 GB, serves http://localhost:4173\n"))
        #expect(plain.contains("pi, 40 min, 922 MB, serves http://localhost:3000 http://localhost:5173\n"))
        #expect(S.view(S.busy).text().contains("↗") == false)
        for columns in [40, 44, 60, 80] {
            var view = S.view(rows, columns: columns)
            view.ink = Ink(Palette(for: ColorCapability(colorsEnabled: true)))
            for line in rows.flatMap({ view.lines($0) }) {
                #expect(Ink.visibleWidth(line) <= columns, "\(columns): \(line)")
            }
        }
    }

    @Test("44 columns: two lines a box, nothing past the edge")
    func narrow() {
        let text = S.view(S.busy, columns: 44).text()
        #expect(text.contains("  ● ~/shop                          41 min\n    claude · npm test               1.2 GB\n"))
        #expect(text.contains("  ◐ ~/notes\n    didn't end on Saturday, work waiting\n"))
        for columns in [40, 44, 60, 75, 76, 80, 120] {
            let colour = Ink(Palette(for: ColorCapability(colorsEnabled: true)))
            for rows in [S.busy, S.broken] {
                var view = S.view(rows, columns: columns)
                view.ink = colour
                for line in [view.header()] + rows.flatMap({ view.lines($0) + view.details($0) }) {
                    #expect(Ink.visibleWidth(line) <= columns, "\(columns): \(line)")
                }
            }
        }
    }

    @Test("build 33 at 44 columns: an opened test row keeps its ids and words, and the next steps don't wrap")
    func narrowLeftovers() {
        let rows = BoxRows.rows([S.leftBlocked], stranded: [S.leftMount], now: S.now)
        #expect(S.view(rows, columns: 80).details(rows[0]) == [
            "      Folders  /private/tmp/rv-containment-F25E…/repo/ws",
            "               /private/tmp/rv-containment-F65E…/repo/ws",
            "      Close    clears both. They sit in the trash for 7 days",
        ])
        let narrow = S.view(rows, columns: 44)
        #expect(narrow.details(rows[0]) == [
            "      Folders  rv-containment-F25E…",
            "               rv-containment-F65E…",
            "      Close    clears both. They sit in",
            "               the trash for 7 days",
        ])
        #expect(narrow.next() == [
            "  > rv box close", "    clears them",
            "  > rv claude", "    starts a box in this folder",
        ])
    }

    @Test("an agent or a script gets whole paths and no marks, and never what an agent did")
    func plain() {
        #expect(S.view(S.busy).plain() == """
            rv box list · 2 working · 1 resting · 1 needs you · 3.1 GB

            working   /Users/chris/CodingProjects/rv  codex, 6 min, 1.0 GB
            working   /Users/chris/shop               claude, 41 min, 1.2 GB
            resting   /Users/chris/api                pi, 40 min, 922 MB
            not ended /Users/chris/notes              work waiting since Dec 19
            leftover  2 from rv's own tests, safe to clear

            Close one: rv box close /Users/chris/notes
            As data: rv box list --robot

            """)
        #expect(S.view(S.busy).plain().contains("npm test") == false)
    }

    @Test("only a folder rv's own tests named, that nothing uses, is a leftover")
    func whoseFolder() {
        #expect(BoxOwnTestFolder(S.test1)?.root == "/private/tmp/rv-containment-F25E10FB-68F9-443F-82FF-F7F51D20E86F")
        #expect(BoxOwnTestFolder("/tmp/rv-containment-812-F25E10FB-68F9-443F-82FF-F7F51D20E86F")?.pid == 812)
        for mine in [
            "/private/tmp/try", "/tmp/rv-containment-notes", "/tmp/rv-containment-", "/tmp",
            "/Users/chris/rv-containment-F25E10FB-68F9-443F-82FF-F7F51D20E86F",
            "/tmp/rv-containment-F25E10FB-68F9-443F-82FF-F7F51D20E86F/../../Users/chris",
            "/tmp/x/rv-containment-F25E10FB-68F9-443F-82FF-F7F51D20E86F",
            "/tmp/rv-containment--5-F25E10FB-68F9-443F-82FF-F7F51D20E86F",
        ] {
            #expect(BoxOwnTestFolder(mine) == nil, "\(mine)")
        }
        // The person's own box in /tmp keeps its row, and so does a test
        // that still runs.
        var own = S.leftBlocked
        own.project = "/private/tmp/try"
        var running = S.leftBlocked
        running.state = .open
        running.runningNow = 0
        let rows = BoxRows.rows([own, running], stranded: [], now: S.now)
        #expect(rows.count == 2)
        #expect(rows.allSatisfy { if case .leftovers = $0 { false } else { true } })
    }

    @Test("a box whose copies rv can't tell apart points at rv doctor, not at close")
    func unsure() {
        var box = S.lost
        box.block = .unsure
        let text = S.view(BoxRows.rows([box], stranded: [], now: S.now)).text()
        #expect(text.contains("✕ ~/api         rv can't tell which copy is yours"))
        #expect(text.contains("> rv doctor   says what rv found"))
        #expect(text.contains("rv box close") == false)
    }

    @Test("the last step in plain words, only for the one agent it belongs to")
    func steps() {
        func step(_ kind: TermStep.Kind, _ subject: String, at seconds: Double = -5, agent: String = "claude") -> TermStep {
            TermStep(time: S.now.addingTimeInterval(seconds), kind: kind, subject: subject, agent: agent)
        }
        #expect(BoxLastStep.words(step(.run, "npm test")) == "npm test")
        #expect(BoxLastStep.words(step(.edit, "Sources/RVCLI/BoxListing.swift")) == "editing BoxListing.swift")
        #expect(BoxLastStep.words(step(.read, "README.md")) == "reading README.md")
        #expect(BoxLastStep.words(step(.said, "I'll look")) == "thinking")
        #expect(BoxLastStep.words(step(.end, "")) == "waiting for you")
        let claude = BoxEndRender.Other(agent: "claude", place: nil, seconds: 60)
        #expect(BoxLastStep.named([claude], steps: [step(.run, "ls"), step(.run, "npm test", at: -1)], now: S.now)
            .map(\.step) == ["npm test"])
        // From before this one started, or of two with one name: not said.
        #expect(BoxLastStep.named([claude], steps: [step(.run, "ls", at: -600)], now: S.now).map(\.step) == [nil])
        #expect(BoxLastStep.named([claude, claude], steps: [step(.run, "ls")], now: S.now).map(\.step) == [nil, nil])
    }
}

@Suite("rv box list: open at the terminal")
struct BoxBoardTests {
    typealias S = BoxListSamples

    static func board(_ rows: [BoxRow]) -> BoxBoard { BoxBoard(rows: rows, home: S.home, now: S.now) }

    @Test("move, open, tick; the keys line follows")
    func keys() {
        var board = Self.board(S.busy)
        let view = S.view(S.busy)
        #expect(board.lines(view, spinner: "⠋").last == "  ↑↓ move   ⏎ open   space tick   x close   esc done")
        #expect(board.press(.enter) == .none)
        #expect(board.lines(view, spinner: "⠋").contains("      Now      editing BoxListing.swift"))
        #expect(board.lines(view, spinner: "⠋").last?.contains("⏎ fold") == true)
        #expect(board.press(.up) == .none)
        #expect(board.cursor == S.busy.last?.id)
        #expect(board.press(.space) == .none)
        #expect(board.press(.up) == .none)
        #expect(board.press(.space) == .none)
        #expect(board.lines(view, spinner: "⠋").last?.contains("x close 2") == true)
        #expect(board.press(.leave) == .leave)
        #expect(board.ticks.isEmpty)
        #expect(BoxBoard.key([27, 91, 65]) == .up)
        #expect(BoxBoard.key([27]) == .leave)
        #expect(BoxBoard.key(Array("x".utf8)) == .close)
    }

    @Test("an agent at work is asked about once; no closes nothing")
    func asksBeforeEnding() {
        var board = Self.board(S.busy)
        _ = board.press(.down)
        #expect(board.press(.close) == .none)
        #expect(board.ask?.question == "End claude in ~/shop, and bring the work home?")
        #expect(board.press(.no) == .none)
        #expect(board.notes == [.quiet("Nothing closed.")])
        _ = board.press(.close)
        #expect(board.press(.right) == .none)
        #expect(board.press(.enter) == .none)
        _ = board.press(.close)
        #expect(board.press(.enter) == .close([S.busy[1]]))
    }

    @Test("leftovers, a hidden folder and a box that didn't end close without a question")
    func noQuestion() {
        var board = Self.board(S.busy)
        _ = board.press(.up)
        #expect(board.press(.close) == .close([S.busy[4]]))
        board = Self.board(S.broken)
        #expect(board.press(.close) == .close([S.broken[0]]))
    }

    @Test("a lost disk is freed only after its own yes, also beside an agent's")
    func asksBeforeFreeing() {
        var board = Self.board(S.broken)
        _ = board.press(.down)
        #expect(board.press(.close) == .none)
        #expect(board.ask?.question == "Free ~/api? Its last changes stay in a disk image.")
        #expect(board.press(.leave) == .none)
        #expect(board.ask == nil)
        _ = board.press(.space)
        _ = board.press(.down)
        _ = board.press(.space)
        #expect(board.press(.close) == .none)
        #expect(board.ask?.about == .ending)
        #expect(board.press(.yes) == .none)
        #expect(board.ask?.about == .freeing)
        #expect(board.press(.yes) == .close([S.broken[1], S.broken[2]]))
    }

    @Test("new rows keep the cursor and ticks where they were; keys wait while boxes close")
    func updates() {
        var board = Self.board(S.busy)
        _ = board.press(.down)
        _ = board.press(.space)
        board.update(Array(S.busy.reversed()), now: S.now)
        #expect(board.cursor == S.busy[1].id)
        #expect(board.ticks == [S.busy[1].id])
        board.remove(S.busy[1].id)
        #expect(board.ticks.isEmpty)
        #expect(board.rows.contains { $0.id == board.cursor })
        board.busy = true
        #expect(board.press(.close) == .none)
        #expect(board.press(.leave) == .none)
    }

    @Test("what a close says, on the list and from rv box close")
    func words() {
        let view = S.view(S.busy)
        func line(_ row: BoxRow, _ outcome: BoxCloseRender.Outcome) -> String {
            BoxBoard.line(BoxCloseWords.note(row, outcome, home: S.home), view: view, spinner: "⠋")
        }
        #expect(line(S.busy[1], .landed(files: 3, stopped: ["claude"], memoryMiB: 1_229))
            == "  ✓ ~/shop closed  3 files landed · 1.2 GB back")
        #expect(line(S.busy[4], .tidied(2)) == "  ✓ 2 leftovers cleared  in the trash for 7 days")
        #expect(line(S.broken[0], .putBack) == "  ✓ Your files are back in ~/shop  nothing lost")
        #expect(line(S.broken[1], .freed(image: nil)) == "  ✓ ~/api is yours again  old changes kept in a disk image")
        #expect(BoxCloseWords.result(
            S.busy[1], .landed(files: 3, stopped: ["claude"], memoryMiB: 1_229), home: S.home, ink: Ink(colorOffPalette)
        ) == """
              ✓ claude stopped
              ✓ 3 files landed in ~/shop
              ✓ Box closed  1.2 GB back

              > rv undo   in ~/shop, takes those 3 files back

            """)
    }
}
