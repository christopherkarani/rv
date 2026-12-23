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
        #expect(text.hasPrefix("◆ rv log"))
        #expect(text.contains("Today       3 commands  ·  1 stopped  ·  1 kept a copy\n"))
        #expect(text.contains("This week   1 stopped  ·  1 copy you can take back"))
        #expect(text.contains("#1"))
        #expect(text.contains("rv"))
        #expect(text.contains("git reset --hard"))
        #expect(text.contains("Hidden: rv's own checks ×1 · 1 call with no agent run"))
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
        #expect(first.contains("last 7 days"))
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
        #expect(lines[0].hasPrefix("◆ rv #1 claude"))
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

    /// 21 Dec Mac captures: at 80 columns rows ran to 82, the hidden line
    /// to 101 and a receipt header to 84.
    @Test func everyScreenFitsItsWidth() throws {
        var calls: [LogActivity] = []
        for index in 0..<300 {
            calls.append(LogActivity(
                time: Self.now.addingTimeInterval(-Double(index) * 600), agent: "claude", session: "s\(index % 3)",
                cwd: "~/CodingProjects/.rv-wave1/box-launch-ids2rz-with-a-long-name",
                command: "python3 ../qa-2026-12-14/rec.py c1218b_term 100 --timeout 15 and then some more words",
                kind: index % 9 == 0 ? .stopped : index % 2 == 0 ? .wouldStop : .ran, rule: "core.git:reset-hard"))
        }
        for index in 0..<4_000 {
            calls.append(LogActivity(time: Self.now.addingTimeInterval(-Double(index)), agent: "claude", session: "rv-doctor",
                                     command: "echo", origin: .rvCheck))
        }
        for index in 0..<47 {
            calls.append(LogActivity(time: Self.now.addingTimeInterval(-Double(index) * 30), agent: "codex", session: nil,
                                     cwd: "/tmp", command: "git reset --hard origin/main && git push origin main --force",
                                     kind: .wouldStop))
        }
        let board = LogBoard(activity: calls, now: Self.now, calendar: Self.utc, observing: true)
        let run = try #require(board.run(named: "1"))
        for width in [80, 110] {
            for ink in [Self.plain, Ink(Palette(for: ColorCapability(colorsEnabled: true)))] {
                let renderer = LogBoardRenderer()
                let screens = [renderer.board(board, ink: ink, width: width, seconds: 15),
                               renderer.receipt(run, board: board, ink: ink, width: width),
                               renderer.other(board, ink: ink, width: width)]
                for line in screens.joined() where ink.colorsEnabled || line.hasPrefix("◆ rv ") == false {
                    #expect(Ink.visibleWidth(line) <= width, "\(width): \(line)")
                }
            }
        }
    }

    @Test func aRunOverDaysSaysBothDays() {
        let first = Self.now.addingTimeInterval(-55 * 3600)
        #expect(LogBoard.span(first, Self.now, now: Self.now, calendar: Self.utc) == "Friday 07:30 → Today 14:30 · 55h")
        #expect(LogBoard.span(Self.now.addingTimeInterval(-600), Self.now, now: Self.now, calendar: Self.utc)
            == "Today 14:20 → 14:30 · 10m")
        #expect(LogBoard.when(first, now: Self.now, calendar: Self.utc) == "Friday 07:30")
    }

    @Test func aSavedBoxCopyIsNeverTheProject() {
        let saved = LogBoard(activity: [
            LogActivity(time: Self.now, agent: "claude", session: "x", cwd: "~/.rv-saved-B6342C5588A4"),
        ], now: Self.now, calendar: Self.utc)
        #expect(saved.runs.first?.folderName == LogBoard.savedCopyLabel)
        let mixed = LogBoard(activity: [
            LogActivity(time: Self.now, agent: "claude", session: "x", cwd: "~/.rv-saved-B6342C5588A4"),
            LogActivity(time: Self.now, agent: "claude", session: "x", cwd: "~/.rv-saved-B6342C5588A4/sub"),
            LogActivity(time: Self.now, agent: "claude", session: "x", cwd: "~/code/rv"),
        ], now: Self.now, calendar: Self.utc)
        #expect(mixed.runs.first?.folderName == "rv")
    }
}
