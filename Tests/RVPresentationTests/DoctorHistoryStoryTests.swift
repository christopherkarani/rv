import RVDomain
import RVPresentation
import Testing

/// History events in, stories out: each break paired with its fix, a week
/// in one line, and what bare `rv` says since the person last looked.
struct DoctorHistoryStoryTests {
    static func event(_ at: Int64, _ kind: DoctorHistoryKind, _ check: String, _ words: String = "w") -> DoctorHistoryEvent {
        DoctorHistoryEvent(at: at, kind: kind, check: check, words: words)
    }

    @Test func aBreakIsClosedByTheNextFixForTheSameCheck() {
        let stories = DoctorHistoryStories.stories([
            Self.event(10, .broke, "a"), Self.event(20, .broke, "b"), Self.event(30, .healed, "a"),
            Self.event(40, .fixedByYou, "b"),
        ])
        #expect(stories.count == 2)
        #expect(stories[0].closed?.at == 30 && stories[0].healedByRV)
        #expect(stories[1].closed?.at == 40 && stories[1].fixedByYou)
    }

    @Test func aRepeatedBreakOrAskWhileOpenIsTheSameStory() {
        let stories = DoctorHistoryStories.stories([
            Self.event(10, .broke, "a"), Self.event(20, .broke, "a"), Self.event(30, .needsYou, "a"),
        ])
        #expect(stories.count == 1)
        #expect(stories[0].waits)
        #expect(stories[0].closed == nil)
    }

    @Test func rvdStoriesCostTheStopsAroundThem() {
        let stories = DoctorHistoryStories.stories(
            [Self.event(10_000, .broke, "rvd-slow"), Self.event(10_100, .healed, "rvd-slow"),
             Self.event(10_000, .broke, "hook-lost-claude")],
            stops: [10_000 - 20 * 60, 9_500, 10_050, 10_200])
        #expect(stories.first { $0.check == "rvd-slow" }?.cost == "2 commands stopped")
        #expect(stories.first { $0.check == "hook-lost-claude" }?.cost == nil)
    }

    @Test func theWeekLineCountsWhoFixedWhat() {
        let all = DoctorWeekSummary(broke: 3, healedByRV: 3, fixedByYou: 0, waiting: 0)
        #expect(all.line == "3 things broke, rv fixed all 3 itself")
        #expect(all.header == "3 things broke, all fixed")
        #expect(DoctorWeekSummary(broke: 2, healedByRV: 1, fixedByYou: 0, waiting: 1).line
            == "2 things broke, rv fixed 1 itself, 1 waits on you")
        #expect(DoctorWeekSummary(broke: 1, healedByRV: 1, fixedByYou: 0, waiting: 0).line == "1 thing broke, rv fixed it itself")
        #expect(DoctorWeekSummary(broke: 1, healedByRV: 0, fixedByYou: 1, waiting: 0).line == "1 thing broke, you fixed it")
        #expect(DoctorHistoryStories.week([]) == nil)
        let week = DoctorHistoryStories.week(DoctorHistoryStories.stories([
            Self.event(1, .broke, "a"), Self.event(2, .healed, "a"), Self.event(3, .needsYou, "b"),
        ]))
        #expect(week == DoctorWeekSummary(broke: 2, healedByRV: 1, fixedByYou: 0, waiting: 1))
    }

    @Test func sinceShowsOnlyHealsAndWaitsAfterTheLastLookNewestThree() {
        var events: [DoctorHistoryEvent] = []
        for index in 0..<5 {
            let at = Int64(100 + index * 10)
            events += [Self.event(at, .broke, "c\(index)", "X\(index) broke · why"), Self.event(at + 1, .healed, "c\(index)", "Fixed \(index)")]
        }
        events.append(Self.event(300, .broke, "you", "Y"))
        events.append(Self.event(301, .fixedByYou, "you", "Z"))
        let stories = DoctorHistoryStories.stories(events)
        let lines = DoctorHistoryStories.since(stories, lastSeen: 105)
        #expect(lines.map(\.head) == ["Fixed 2", "Fixed 3", "Fixed 4"])
        #expect(lines[0].detail == "why")
        let waiting = DoctorHistoryStories.since(
            DoctorHistoryStories.stories([Self.event(500, .needsYou, "pin", "This Mac trusts a different rv build")]),
            lastSeen: 400)
        #expect(waiting == [DoctorSinceLine(healed: false, head: "This Mac trusts a different rv build", at: 500, detail: "waits on you")])
    }
}
