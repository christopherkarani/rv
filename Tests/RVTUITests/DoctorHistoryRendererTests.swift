import RVDomain
import RVPresentation
import RVTheme
import RVTUI
import Testing

/// `rv doctor history`, bare `rv`'s `Since you last looked:` and doctor's
/// week line, as the page's scenes show them.
struct DoctorHistoryRendererTests {
    // UTC: 20:12 and 20:42 on Fri 11 Dec, 00:03 on Sat 12 Dec, 14:40 on Wed 9 Dec.
    static let t2012: Int64 = 1_797_019_920
    static let t2042: Int64 = 1_797_021_720
    static let t0003: Int64 = 1_797_033_780
    static let t1440: Int64 = 1_796_827_200

    static let renderer = DoctorHistoryRenderer(
        day: { seconds in
            switch seconds / 86_400 {
            case t2012 / 86_400: "Fri 11 Dec"
            case t0003 / 86_400: "Sat 12 Dec"
            default: "Wed 9 Dec"
            }
        },
        time: { seconds in
            let minutes = (seconds % 86_400) / 60
            let hh = minutes / 60, mm = minutes % 60
            return (hh < 10 ? "0" : "") + "\(hh):" + (mm < 10 ? "0" : "") + "\(mm)"
        })

    static let events = [
        DoctorHistoryEvent(at: t1440, kind: .broke, check: "rvd-slow", words: "rvd was slow"),
        DoctorHistoryEvent(at: t1440 + 60, kind: .healed, check: "rvd-slow", words: "Restarted rvd"),
        DoctorHistoryEvent(
            at: t2012, kind: .broke, check: "box-helper-old",
            words: "Boxes couldn't open · rv was swapped to a new build, 2 box helpers from the old one kept running"),
        DoctorHistoryEvent(at: t2042, kind: .fixedByYou, check: "box-helper-old", words: "rv doctor stopped 2 old box helpers"),
        DoctorHistoryEvent(at: t0003, kind: .broke, check: "hook-lost-claude",
                           words: "Claude Code lost rv's hook · its settings file was rewritten"),
        DoctorHistoryEvent(at: t0003, kind: .healed, check: "hook-lost-claude", words: "Put Claude Code's hook back · proved"),
    ]

    @Test func historyPairsEachBreakWithItsFixNewestDayFirst() {
        let stories = DoctorHistoryStories.stories(Self.events, stops: [Self.t1440 - 30, Self.t1440, Self.t1440 + 20])
        let lines = Self.renderer.render(stories, palette: colorOffPalette)
        #expect(lines == [
            "Last 7 days · 3 things broke, all fixed",
            "",
            "Sat 12 Dec",
            "  00:03  ✕ Claude Code lost rv's hook · its settings file was rewritten",
            "  00:03  ✓ Healed by rv · put Claude Code's hook back · proved",
            "",
            "Fri 11 Dec",
            "  20:12  ✕ Boxes couldn't open",
            "         rv was swapped to a new build, 2 box helpers from the old one kept running",
            "  20:42  ✓ Fixed by you · rv doctor stopped 2 old box helpers",
            "",
            "Wed 9 Dec",
            "  14:40  ✕ rvd was slow",
            "         cost: 3 commands stopped",
            "  14:41  ✓ Healed by rv · restarted rvd",
        ])
    }

    @Test func aBreakThatWaitsSaysSoInAmber() {
        let stories = DoctorHistoryStories.stories([
            DoctorHistoryEvent(at: Self.t2012, kind: .needsYou, check: "trust-pin", words: "This Mac trusts a different rv build"),
        ])
        let lines = Self.renderer.render(stories, palette: colorOffPalette)
        #expect(lines[0] == "Last 7 days · 1 thing broke, 1 waits on you")
        #expect(lines.contains("         ◐ Waits on you · rv doctor"))
    }

    @Test func nothingBrokeIsOneLine() {
        #expect(Self.renderer.render([], palette: colorOffPalette) == ["Last 7 days · nothing broke"])
    }

    @Test func sinceYouLastLookedShowsTheHealsAndTheHint() {
        let stories = DoctorHistoryStories.stories(Self.events)
        let lines = Self.renderer.since(DoctorHistoryStories.since(stories, lastSeen: Self.t2042), palette: colorOffPalette)
        #expect(lines == [
            "Since you last looked:",
            "  ✓ Put Claude Code's hook back at 00:03 · its settings file was rewritten · proved",
            "",
            "> What happened: rv doctor history",
        ])
        #expect(Self.renderer.since(DoctorHistoryStories.since(stories, lastSeen: Self.t0003), palette: colorOffPalette).isEmpty)
    }

    /// The verdict counts what needs the person now; the week line doesn't
    /// repeat a different count of it.
    @Test func theGlanceWeekLineLeavesWaitingToTheVerdict() {
        var model = DoctorGlanceRendererTests.healthy
        model.week = DoctorWeekSummary(broke: 12, healedByRV: 1, fixedByYou: 0, waiting: 11)
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette)
        #expect(lines.contains("  This week 12 things broke, rv fixed 1 itself"))
        #expect(lines.contains { $0.contains("wait on you") } == false)
    }

    @Test func theGlanceHasTheWeekLineAndItsHint() {
        var model = DoctorGlanceRendererTests.healthy
        model.week = DoctorWeekSummary(broke: 3, healedByRV: 3, fixedByYou: 0, waiting: 0)
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette)
        #expect(lines.suffix(5) == [
            "",
            "  This week 3 things broke, rv fixed all 3 itself",
            "",
            "> What happened: rv doctor history",
            "> Everything: rv doctor --details",
        ])
    }

    @Test func theGlanceLeavesTheWeekOutWhenNothingBroke() {
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(DoctorGlanceRendererTests.healthy, palette: colorOffPalette)
        #expect(lines.contains { $0.contains("This week") || $0.contains("What happened") } == false)
    }

    @Test func lowerFirstKeepsNamesAndRv() {
        #expect(DoctorHistoryRenderer.lowerFirst("Restarted rvd") == "restarted rvd")
        #expect(DoctorHistoryRenderer.lowerFirst("RVApprovals started") == "RVApprovals started")
        #expect(DoctorHistoryRenderer.lowerFirst("rv doctor stopped") == "rv doctor stopped")
    }
}
