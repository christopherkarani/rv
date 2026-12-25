import Foundation
import RVIsolation
import RVTheme
import Testing
@testable import RVCLI

/// `rv box close` (scene 11, approved 19 Dec 2026).
@Suite("rv box close")
struct BoxCloseTests {
    static let now = Date(timeIntervalSince1970: 1_766_145_600)

    static let boxes = [
        BoxListing(project: "/Users/chris/rv_test", workspace: UUID(), state: .open,
                   lastActive: now.addingTimeInterval(-60), walls: ["vm"],
                   running: [.init(agent: "claude", place: "ttys004", seconds: 41 * 60)], runningNow: 1),
        BoxListing(project: "/Users/chris/qa-pi-4", workspace: UUID(), state: .open,
                   lastActive: now.addingTimeInterval(-3_600), walls: ["vm"],
                   agents: [.init(agent: "pi", ordinal: 0, branch: nil, detached: false)], runningNow: 0),
        BoxListing(project: "/Users/chris/qa-pi-3", workspace: UUID(), state: .unfinished,
                   lastActive: now.addingTimeInterval(-7_200)),
        BoxListing(project: "/private/tmp/rv-containment-0F2D/repo/ws", workspace: UUID(), state: .starting,
                   lastActive: now.addingTimeInterval(-9_000)),
        BoxListing(project: "/Users/chris/broken", workspace: UUID(), state: .blocked,
                   lastActive: now.addingTimeInterval(-9_000)),
    ]

    @Test("the words: a folder, --all, or nothing to pick")
    func parses() {
        #expect(BoxCloseRequest.parse([]) == .success(.pick))
        #expect(BoxCloseRequest.parse(["--all"]) == .success(.all))
        #expect(BoxCloseRequest.parse(["~/qa-pi-4"]) == .success(.folder("~/qa-pi-4")))
        #expect(BoxCloseRequest.parse(["--help"]) == .success(.pick))
        #expect((try? BoxCloseRequest.parse(["--all", "~/x"]).get()) == nil)
        #expect((try? BoxCloseRequest.parse(["a", "b"]).get()) == nil)
        #expect((try? BoxCloseRequest.parse(["--force"]).get()) == nil)
        #expect(BoxPlan.target(["close", "--all"]) == .success(.close(.all)))
        #expect(BoxPlan.target(["close"]) == .success(.close(.pick)))
    }

    @Test("--all leaves a box another window is starting; a stuck start goes")
    func allLeavesAStart() {
        let starting = BoxListing(project: "/Users/chris/new", workspace: UUID(), state: .starting,
                                  lastActive: Self.now.addingTimeInterval(-20))
        let boxes = Self.boxes + [starting]
        #expect(BoxCloseRun.closedByAll(boxes, now: Self.now).map(\.project) == [
            "/Users/chris/rv_test", "/Users/chris/qa-pi-4", "/Users/chris/qa-pi-3",
            "/private/tmp/rv-containment-0F2D/repo/ws",
        ])
        #expect(BoxCloseRun.startingKept(boxes, home: "/Users/chris", now: Self.now, ink: Ink(colorOffPalette)) == [
            "◐ ~/new is starting now · it stays on · rv box close ~/new closes it",
        ])
    }

    @Test("the picker: the ones that didn't end and test boxes ticked, a working agent not, rv doctor's left out")
    func picker() {
        let choices = BoxCloseRender.choices(Self.boxes, home: "/Users/chris", now: Self.now)
        #expect(choices.map(\.place) == ["~/qa-pi-4", "~/qa-pi-3", "~/rv_test", "test box "])
        #expect(choices.map(\.detail) == [
            "pi · its window closed", "didn't end · work waiting", "claude working · 41 min", "temp folder · stuck starting",
        ])
        var pick = BoxClosePick(choices: choices)
        #expect(pick.picked == [0, 1, 3])
        let lines = BoxCloseRender.picker(pick, ink: Ink(colorOffPalette))
        #expect(lines == [
            "  Close which boxes? space picks · enter closes · a all",
            "  ◉ ~/qa-pi-4 pi · its window closed",
            "  ◉ ~/qa-pi-3 didn't end · work waiting",
            "  ◯ ~/rv_test claude working · 41 min",
            "  ◉ test box  temp folder · stuck starting",
        ])
        #expect(pick.press(.down) == .again)
        #expect(pick.press(.toggle) == .again)
        #expect(pick.picked == [0, 3])
        #expect(pick.press(.all) == .again)
        #expect(pick.picked == [0, 1, 2, 3])
        #expect(pick.press(.all) == .again)
        #expect(pick.picked.isEmpty)
        #expect(pick.press(.enter) == .cancel)
        #expect(pick.press(.toggle) == .again)
        #expect(pick.press(.enter) == .close)
        #expect(pick.pickedBoxes.map(\.project) == ["/Users/chris/qa-pi-3"])
        #expect(pick.press(.up) == .again)
        #expect(pick.cursor == 0)
        #expect(pick.press(.cancel) == .cancel)
    }

    @Test("rows and the summary: files landed, memory back, what keeps running, what is still on")
    func summary() {
        let ink = Ink(colorOffPalette)
        #expect(BoxCloseRender.doneDetail(.landed(files: 3, stopped: ["pi"], memoryMiB: 2048)) == "pi stopped · 3 files landed")
        #expect(BoxCloseRender.doneDetail(.landed(files: 0, stopped: [], memoryMiB: nil)) == "nothing changed")
        #expect(BoxCloseRender.doneDetail(.landed(files: 0, stopped: [], memoryMiB: nil, kept: ["/k"])) == "its work did not land")
        #expect(BoxCloseRender.doneDetail(.cleared) == "cleared")
        #expect(BoxCloseRender.summary([
            ("~/qa-pi-4", .landed(files: 3, stopped: ["pi"], memoryMiB: 2048)),
            ("~/qa-pi-3", .landed(files: 2, stopped: [], memoryMiB: nil)),
            ("test box", .cleared),
        ], keptRunning: ["~/rv_test"], ink: ink) == """
            ✓ 3 boxes closed · 5 files landed · 2.0 GB back
              rv undo in a folder takes its landing back · ~/rv_test keeps running

            """)
        #expect(BoxCloseRender.summary([("~/x", .failed("rv doctor"))], keptRunning: [], ink: ink) == "✕ ~/x  rv doctor\n")
        #expect(BoxCloseRender.summary(
            [("~/x", .landed(files: 0, stopped: [], memoryMiB: nil, kept: ["/Users/chris/.config/rv/boxes/ab/kept-1"]))],
            keptRunning: [], home: "/Users/chris", ink: ink) == """
            ✓ 1 box closed · 0 files landed
            ◐ ~/x  was cut off, so its work is kept in ~/.config/rv/boxes/ab/kept-1

            """)
    }

    @Test("a VM left on after its box ended gets a row, its memory, and a tick (Mac, 19 Dec: rv_test's hold)")
    func vmLeftOn() throws {
        let utc = try #require(TimeZone(identifier: "UTC"))
        let boxes = [
            BoxListing(project: "/Users/chris/rv_test", workspace: UUID(), state: .vmOnly, lastActive: Self.now,
                       walls: ["vm"], holds: [5402], memoryInUseMiB: 1100),
            BoxListing(project: "/Users/chris/qa-pi-3", workspace: UUID(), state: .unfinished,
                       lastActive: Self.now.addingTimeInterval(-7_200), holds: [12159], memoryInUseMiB: 1100),
        ]
        #expect(BoxListRender.text(boxes, home: "/Users/chris", timeZone: utc, now: Self.now) == """
            rv box list · 2 boxes · 1 didn't end · 2 VMs on · 2.1 GB in use

              ◐ ~/qa-pi-3   didn't end · Dec 19 · work waiting · VM still on   1.1 GB
              ◐ ~/rv_test   ended · its VM is still on   1.1 GB

            > Close boxes: rv box close · one: rv box close ~/qa-pi-3 · all: rv box close --all

            """)
        let pick = BoxClosePick(choices: BoxCloseRender.choices(boxes, home: "/Users/chris", now: Self.now))
        #expect(pick.picked == [0, 1])
    }
}

@Suite("Box start: leftovers turned off")
struct BoxTidiedTests {
    @Test("old helpers and empty VMs in one dim row; nothing, no row")
    func words() {
        #expect(BoxEndRender.tidied(0) == nil)
        #expect(BoxEndRender.tidied(1) == "a box helper from an older rv · turned off")
        #expect(BoxEndRender.tidied(2, vms: 1) == "2 box helpers from an older rv and a VM nobody was in · turned off")
        #expect(BoxEndRender.tidied(0, vms: 3) == "3 VMs nobody was in · turned off")
    }
}

/// `rv box list` with resting boxes (approved 19 Dec 2026, "Lighter rv boxes").
@Suite("rv box list: resting boxes")
struct BoxListRestingTests {
    static let now = Date(timeIntervalSince1970: 1_766_145_600)

    @Test("working and resting counts, a dim ☾ row, and the wake hint")
    func restingLook() {
        let utc = TimeZone(identifier: "UTC")!
        let boxes = [
            BoxListing(project: "/Users/chris/api", workspace: UUID(), state: .open,
                       lastActive: Self.now, walls: ["vm"],
                       running: [.init(agent: "claude", place: "ttys004", seconds: 720)], runningNow: 1,
                       memoryInUseMiB: 1_229),
            BoxListing(project: "/Users/chris/qa-mcp", workspace: UUID(), state: .open,
                       lastActive: Self.now, walls: ["vm"],
                       running: [.init(agent: "pi", place: "ttys005", seconds: 4_000)], runningNow: 1,
                       memoryInUseMiB: 1_229, restingSince: Self.now.addingTimeInterval(-2_400)),
            BoxListing(project: "/Users/chris/rv_test", workspace: UUID(), state: .open,
                       lastActive: Self.now.addingTimeInterval(-60), walls: ["vm"],
                       running: [.init(agent: "codex", place: "ttys006", seconds: 9_000)], runningNow: 1,
                       memoryInUseMiB: 1_024, restingSince: Self.now.addingTimeInterval(-7_200)),
        ]
        #expect(BoxListRender.text(boxes, home: "/Users/chris", timeZone: utc, now: Self.now) == """
            rv box list · 3 boxes · 1 working · 2 resting · 3.4 GB in use

                ~/api       claude · working · 12 min   1.2 GB
              ☾ ~/qa-mcp    pi · resting 40 min   1.2 GB
              ☾ ~/rv_test   codex · resting 2 h   1.0 GB

              resting boxes use no CPU · any key in their tab wakes them

            """)
        // Nothing rests: the list reads as before.
        let awake = boxes.map { box -> BoxListing in
            var box = box
            box.restingSince = nil
            return box
        }
        #expect(BoxListRender.text(awake, home: "/Users/chris", timeZone: utc, now: Self.now)
            .hasPrefix("rv box list · 3 boxes · 3 running · 3.4 GB in use\n\n"))
        // Resting boxes still count as working for rv box close.
        #expect(boxes.allSatisfy { BoxListRender.kind($0, now: Self.now) == .working })
    }
}
