import Foundation
import RVDomain
import RVPresentation
import RVTheme
@testable import RVTUI
import Testing

/// `rv log` drawn: the board, a run's receipt and `rv log other`, colour
/// off (a pipe or an agent) and on.
struct LogBoardRendererTests {
    static let now = Date(timeIntervalSince1970: 1_795_357_800) // 2026-11-22 14:30 UTC
    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    static func call(
        _ minutesAgo: Double, session: String? = "s-a", kind: LogActivity.Kind = .ran, command: String = "git status",
        rule: String? = nil, origin: LogActivity.Origin = .agent
    ) -> LogActivity {
        LogActivity(time: now.addingTimeInterval(-minutesAgo * 60), agent: "claude", session: session, cwd: "~/code/rv",
                    command: command, kind: kind, rule: rule, origin: origin)
    }

    static let board = LogBoard(activity: [
        call(40), call(35, kind: .stopped, command: "git reset --hard", rule: "core.git:reset-hard"),
        call(30, kind: .copied, command: "rm -rf build", rule: "core.filesystem:rm-rf"),
        call(20, session: "rv-proof-x", kind: .wouldStop, command: "rm -rf ~", origin: .rvCheck),
        call(15, session: nil, kind: .wouldStop, command: "rm -rf /tmp/x", rule: "core.filesystem:rm-rf"),
    ], now: now, calendar: utc)

    static let plain = Ink(colorOffPalette)

    @Test func theBoardSaysWhatHappenedInWords() {
        let text = LogBoardRenderer().board(Self.board, ink: Self.plain, width: 90).joined(separator: "\n")
        #expect(text.hasPrefix("rv log"))
        #expect(text.contains("Today       3 commands  ·  1 stopped  ·  1 kept a copy\n"))
        #expect(text.contains("This week   1 stopped  ·  1 copy you can take back"))
        #expect(text.contains("#1"))
        #expect(text.contains("rv"))
        #expect(text.contains("git reset --hard"))
        #expect(text.contains("rv doctor ×1, 1 call with no agent run"))
        #expect(text.contains("rv log other"))
        #expect(text.contains("rv log 1"))
        #expect(text.contains("\u{1B}") == false)
        #expect(text.contains("rv-proof") == false)
    }

    @Test func observeModeShowsItsPill() {
        let board = LogBoard(activity: [Self.call(5, kind: .wouldStop, rule: "core.git:reset-hard")],
                             now: Self.now, calendar: Self.utc, observing: true)
        let first = LogBoardRenderer().board(board, ink: Self.plain, width: 90)[0]
        #expect(first.contains("observing"))
        #expect(first.contains("nothing stops"))
    }

    @Test func anEmptyLogPointsAtDoctor() {
        let board = LogBoard(activity: [], now: Self.now, calendar: Self.utc)
        let text = LogBoardRenderer().board(board, ink: Self.plain, width: 80).joined(separator: "\n")
        #expect(text.contains("No agent commands"))
        #expect(text.contains("rv doctor"))
    }

    @Test func theReceiptListsStopsBeforeCopies() throws {
        let run = try #require(Self.board.run(named: "1"))
        let lines = LogBoardRenderer().receipt(run, board: Self.board, ink: Self.plain, width: 90)
        let text = lines.joined(separator: "\n")
        #expect(lines[0].hasPrefix("rv #1 claude"))
        #expect(text.contains("Ran         3 commands"))
        #expect(text.contains("Stopped     1"))
        let stop = try #require(text.range(of: "git reset --hard"))
        let copy = try #require(text.range(of: "rm -rf build"))
        #expect(stop.lowerBound < copy.lowerBound)
        #expect(text.contains("rv undo"))
    }

    @Test func otherListsSessionlessCalls() {
        let text = LogBoardRenderer().other(Self.board, ink: Self.plain, width: 90).joined(separator: "\n")
        #expect(text.contains("1 call with no agent run"))
        #expect(text.contains("rm -rf /tmp/x"))
    }

    @Test func colourOnDrawsBarsAndStrips() {
        let ink = Ink(Palette(for: ColorCapability(colorsEnabled: true)))
        let text = LogBoardRenderer().board(Self.board, ink: ink, width: 90).joined(separator: "\n")
        #expect(text.contains("▌"))
        #expect(text.contains("▇"))
    }

    @Test func countsUseCommas() {
        #expect(LogBoardRenderer.count(2477) == "2,477")
        #expect(LogBoardRenderer.count(12) == "12")
    }
}
