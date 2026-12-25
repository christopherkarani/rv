import Foundation
import Testing
import RVDomain
@testable import RVPresentation

/// `rv log`'s day board: runs numbered newest first, today and the week
/// counted from agents' calls only, rv's own checks and session-less
/// calls set apart.
@Suite("rv log day board")
struct LogBoardTests {
    static let now = Date(timeIntervalSince1970: 1_795_357_800) // 2026-11-22 14:30 UTC
    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    static func call(
        _ minutesAgo: Double, session: String? = "s-a", kind: LogActivity.Kind = .ran, command: String = "git status",
        cwd: String = "~/code/rv", origin: LogActivity.Origin = .agent, agent: String = "claude", rule: String? = nil
    ) -> LogActivity {
        LogActivity(time: now.addingTimeInterval(-minutesAgo * 60), agent: agent, session: session, cwd: cwd,
                    command: command, kind: kind, rule: rule, origin: origin)
    }

    static func board(_ calls: [LogActivity], observing: Bool = false) -> LogBoard {
        LogBoard(activity: calls, now: now, calendar: utc, observing: observing)
    }

    @Test func runsAreNumberedNewestFirst() {
        let board = Self.board([
            Self.call(300, session: "old-1"), Self.call(290, session: "old-1"),
            Self.call(10, session: "new-2", kind: .stopped, rule: "core.git:reset-hard"),
        ])
        #expect(board.runs.map(\.session) == ["new-2", "old-1"])
        #expect(board.runs.map(\.number) == [1, 2])
        #expect(board.runs[1].commands == 2)
        #expect(board.runs[0].stopped == 1)
        #expect(board.newestStop?.run == 1)
    }

    @Test func aRunIsNamedByNumberLastOrSessionPrefix() {
        let board = Self.board([Self.call(30, session: "5eab784f"), Self.call(5, session: "bfef173c")])
        #expect(board.run(named: "1")?.session == "bfef173c")
        #expect(board.run(named: "#2")?.session == "5eab784f")
        #expect(board.run(named: "last")?.session == "bfef173c")
        #expect(board.run(named: "5eab")?.session == "5eab784f")
        #expect(board.run(named: "9") == nil)
        #expect(board.run(named: "zz") == nil)
    }

    /// A session id can start with digits: a number names a run only when
    /// the board shows that number.
    @Test func digitsThatAreNoRunNumberNameASession() {
        let board = Self.board([Self.call(30, session: "5eab784f"), Self.call(5, session: "41907c22"), Self.call(3, session: "0012ab")])
        #expect(board.run(named: "41907")?.session == "41907c22")
        #expect(board.run(named: "0012")?.session == "0012ab")
        #expect(board.run(named: "3")?.session == "5eab784f")
        #expect(board.run(named: "01") == nil)
    }

    @Test func rvChecksAndSessionlessCallsStayOffTheRuns() {
        let board = Self.board([
            Self.call(20, session: "rv-proof-1", kind: .wouldStop, command: "rm -rf ~", origin: .rvCheck),
            Self.call(19, session: nil, kind: .wouldStop, command: "rm -rf /tmp/x"),
            Self.call(18, session: nil, kind: .ran, command: "ls"),
            Self.call(5),
        ])
        #expect(board.runs.count == 1)
        #expect(board.rvChecks == 1)
        #expect(board.other.count == 1)
        #expect(board.todayWouldStop == 0)
        #expect(board.otherBursts.count == 1)
    }

    @Test func todayAndTheWeekCountOnlyAgents() {
        let board = Self.board([
            Self.call(60 * 24 * 2, kind: .stopped),
            Self.call(30, kind: .wouldStop),
            Self.call(20, kind: .copied),
            Self.call(10),
            Self.call(5, session: "rv-doctor", origin: .rvCheck),
        ])
        #expect(board.todayCommands == 3)
        #expect(board.todayCopied == 1)
        #expect(board.week.reduce(0, +) == 2)
        #expect(board.week[6] == 1)
        #expect(board.weekStopped == 1)
    }

    @Test func callsOutsideTheWindowAreDropped() {
        let board = Self.board([Self.call(60 * 24 * 8), Self.call(1)])
        #expect(board.runs.first?.commands == 1)
    }

    @Test func theProgramSkipsEnvAndSudo() {
        #expect(LogBoard.program("FOO=1 sudo git push") == "git")
        #expect(LogBoard.program("cd x && swift build") == "swift")
        #expect(LogBoard.program("sudo git pull") == "git")
        #expect(LogBoard.program("sudo -u www git pull") == "git")
        #expect(LogBoard.program("sudo -nu www -- git pull") == "git")
        #expect(LogBoard.program("sudo --user=www -E git pull") == "git")
        #expect(LogBoard.program("sudo --user www nice -n 10 make") == "make")
        #expect(LogBoard.program("nice -n10 make") == "make")
        #expect(LogBoard.program("env -i -u HOME A=1 git status") == "git")
        #expect(LogBoard.program("time -p swift build") == "swift")
        #expect(LogBoard.program("sudo -l") == nil)
        #expect(LogBoard.program(nil) == nil)
    }

    @Test func lengthsReadShort() {
        #expect(LogBoard.length(20) == "<1m")
        #expect(LogBoard.length(36 * 60) == "36m")
    }
}
