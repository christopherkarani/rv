import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVTerm
import Testing
@testable import RVCLI
import RVTheme

/// `rv term` over a real config folder: what it reads, and the frame it
/// draws from it. Never touches `~/.config/rv`.
@Suite("rv term")
struct TermCommandTests {
    static func fixture(now: Date) throws -> HomeDirectory {
        let home = try isolatedHome()
        let config = RVPolicyPaths.configDirectory(home: home)
        let log = DecisionLog(configDirectory: config)
        let rows: [(TimeInterval, DecisionVerdict, String, String?)] = [
            (-1_500, .allowed, "git status", nil),
            (-1_200, .allowed, "swift build", nil),
            (-600, .allowed, "rm -rf build", nil),
            (-300, .denied, "git reset --hard", "core.git:reset-hard"),
            (-20, .allowed, "ls -la", nil),
        ]
        for (offset, verdict, command, rule) in rows {
            #expect(log.append(DecisionRecord(
                time: now.addingTimeInterval(offset), verdict: verdict, host: .hook(.claude), tool: .bash,
                command: command, cwd: "~/src/rv", rule: rule, session: "s-1"), now: now))
        }
        // The would-stop the allowed `rm -rf build` was, and the deny.
        #expect(AuditLog.append(AuditEvent(
            time: now.addingTimeInterval(-600), kind: .commandObserved, decision: .allowed,
            subject: "core.filesystem:rm-rf", agent: "claude", source: "hook"), configDirectory: config))
        #expect(AuditLog.append(AuditEvent(
            time: now.addingTimeInterval(-300), kind: .commandDenied, decision: .denied,
            subject: "core.git:reset-hard", agent: "claude", source: "hook"), configDirectory: config))
        return home
    }

    static func text(_ lines: [TermLine]) -> [String] {
        lines.map { $0.map(\.text).joined() }
    }

    /// Local noon today. The fixture's rows reach 25 minutes back, so a
    /// test that takes the real clock counts fewer of them as "today"
    /// when it runs just after midnight.
    static func noon(calendar: Calendar = .current) -> Date {
        calendar.startOfDay(for: Date()).addingTimeInterval(12 * 3_600)
    }

    @Test func glanceFromARealFolder() throws {
        let now = Self.noon()
        let home = try Self.fixture(now: now)
        var sources = TermSources(home: home)
        var state = TermState(now: now)
        sources.refresh(&state, now: now)
        let lines = Self.text(TermScreen.render(state, width: 80, height: 24))
        #expect(lines.count == 24)
        #expect(lines.allSatisfy { $0.count <= 80 })
        #expect(lines.contains { $0.contains("Nothing needs you.") })
        #expect(lines.contains { $0 == "   Today   5 commands  ·  ✕ 1 stopped  ·  ◐ 1 would stop" })
        // The one-line strip shows the would-stop and the stop in their minutes.
        #expect(lines.contains { $0.contains("Last 30 minutes") && $0.contains("◐····✕") })
        #expect(lines.contains { $0.hasPrefix("   Last 30 minutes") && $0.hasSuffix("5  ✕ 1  ◐ 1") })
    }

    /// Observe set per agent (as `rv setup --observe` does) is observe:
    /// the header must not say rv is guarding.
    @Test func observeForAnAgentIsObserve() throws {
        let home = try Self.fixture(now: Self.noon())
        let config = RVPolicyPaths.configDirectory(home: home)
        try Data(#"{"guard":{"hosts":{"claude":"observe"}}}"#.utf8).write(to: config.appendingPathComponent("config.json"))
        #expect(TermSources(home: home).mode() == .watching)
    }

    /// `rv observe on` writes `guard.observe = "all"`.
    @Test func observeOnIsObserve() throws {
        let home = try Self.fixture(now: Self.noon())
        let config = RVPolicyPaths.configDirectory(home: home)
        try Data(#"{"guard":{"observe":"all"}}"#.utf8).write(to: config.appendingPathComponent("config.json"))
        #expect(TermSources(home: home).mode() == .watching)
        try Data(#"{"guard":{"observe":"none"}}"#.utf8).write(to: config.appendingPathComponent("config.json"))
        #expect(TermSources(home: home).mode() == .guarding)
    }

    /// A rule with no harm line still reads in words, from its pack's
    /// reason: never its id.
    @Test func aRuleWithoutAHarmLineReadsInWords() throws {
        let row = TermRow(time: Date(), event: .wouldStop, agent: "claude", text: "echo done > $LOG_FILE",
                          cwd: "~/src/rv", rule: "core.filesystem:redirect-truncate-dynamic-path")
        let card = try #require(TermStopCards.card(row))
        #expect(!card.headline.isEmpty)
        #expect(!card.headline.contains("redirect-truncate") && !card.headline.contains("redirect truncate dynamic path"))
    }

    @Test func streamPairsTheWouldStopWithItsCommand() throws {
        let now = Self.noon()
        let home = try Self.fixture(now: now)
        var sources = TermSources(home: home)
        var state = TermState(now: now, start: .stream)
        sources.refresh(&state, now: now)
        let lines = Self.text(TermScreen.render(state, width: 132, height: 24))
        #expect(lines.contains { $0.contains("◐  claude        rm -rf build") && $0.contains("deleting files") })
        #expect(state.rows.first { $0.text == "rm -rf build" }?.rule == "core.filesystem:rm-rf")
        #expect(lines.contains { $0.contains("✕") && $0.contains("git reset --hard") })
        #expect(lines.filter { $0.contains("git reset --hard") }.count == 1)
        #expect(!lines.contains { $0.contains("(command not logged)") })
    }

    @Test func aSecondRefreshReadsOnlyWhatIsNew() throws {
        let now = Self.noon()
        let home = try Self.fixture(now: now)
        var sources = TermSources(home: home)
        var state = TermState(now: now)
        sources.refresh(&state, now: now)
        sources.refresh(&state, now: now)
        #expect(state.rows.count == 5)
        #expect(state.checkedToday == 5)
        #expect(state.tally.stoppedToday == 1)
    }

    /// Days that can reach neither Stream nor today's count are not read,
    /// and what is shown is what reading all of them shows.
    @Test func aBusyWeekShowsWhatReadingAllOfItShows() throws {
        let now = Self.noon()
        let home = try isolatedHome()
        let log = DecisionLog(configDirectory: RVPolicyPaths.configDirectory(home: home))
        for back in 0..<5 {
            for index in 0..<240 {
                let time = now.addingTimeInterval(-Double(back) * 86_400 - Double(index / 3))
                log.append(DecisionRecord(
                    time: time, verdict: index % 40 == 0 ? .denied : .allowed, host: .hook(.claude), tool: .bash,
                    command: index % 6 == 0 ? "echo rv-doctor-speed-check" : "c\(back).\(index)"), now: now)
            }
        }
        var sources = TermSources(home: home)
        var state = TermState(now: now)
        sources.refresh(&state, now: now)
        var whole = TermState(now: now)
        whole.absorb(decisions: log.read(after: nil, now: now).records, now: now)
        #expect(state.checkedToday == 200)
        #expect(state.checkedToday == whole.checkedToday)
        #expect(state.rows.count == TermState.rowLimit)
        #expect(state.rows.map(\.text) == whole.rows.map(\.text))
        #expect(state.rows.map(\.time) == whole.rows.map(\.time))

        let quiet = state.rows
        sources.refresh(&state, now: now)
        #expect(state.rows == quiet)
    }

    /// Seven minutes past midnight, three of the five rows are yesterday's.
    @Test func rowsFromBeforeMidnightAreNotToday() throws {
        let now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(420)
        let home = try Self.fixture(now: now)
        var sources = TermSources(home: home)
        var state = TermState(now: now)
        sources.refresh(&state, now: now)
        #expect(state.rows.count == 5)
        #expect(state.checkedToday == 2)
    }

    @Test func noDecisionLogShowsNoCountRatherThanZero() throws {
        let home = try isolatedHome()
        var sources = TermSources(home: home)
        var state = TermState(now: Date(), start: .stream)
        sources.refresh(&state)
        #expect(state.checkedToday == nil)
        let lines = Self.text(TermScreen.render(state, width: 80, height: 24))
        #expect(lines.contains { $0.contains("keeps no decision log yet") })
    }

    @Test func keysDecode() {
        #expect(TermKey.decode([0x1B]) == [.input(.navigation(.escape))])
        #expect(TermKey.decode([0x1B, 0x5B, 0x5A]) == [.input(.navigation(.backTab))])
        #expect(TermKey.decode([0x1B, 0x5B, 0x41]) == [.input(.up)])
        #expect(TermKey.decode([0x1B, 0x5B, 0x44]) == [.input(.left)])
        #expect(TermKey.decode([0x1B, 0x5B, 0x31, 0x7E]) == [.other])
        // Printable keys stay characters; TermState maps them.
        let typed = TermKey.decode(Array("2 f?qjG".utf8))
        #expect(typed == [
            .input(.character("2")), .input(.navigation(.space)), .input(.character("f")), .input(.character("?")),
            .input(.character("q")), .input(.character("j")), .input(.character("G")),
        ])
        let meant: [TermInput] = typed.compactMap {
            guard case .input(let input) = $0 else { return nil }
            if case .character(let character) = input { return TermInput.command(for: character) }
            return input
        }
        #expect(meant == [.navigation(.digit(2)), .navigation(.space), .filter, .keys, .quit, .down])
        #expect(TermKey.decode([0x0B]) == [.input(.palette)])
        #expect(TermKey.decode([0x7F]) == [.input(.backspace)])
        #expect(TermKey.decode([0xC3, 0xA9]) == [.other, .other])
        #expect(TermKey.decode([0x0D]) == [.input(.enter)])
        #expect(TermKey.decode([0x03]) == [.exit])
        #expect(TermKey.decode([0x09]) == [.input(.navigation(.tab))])
    }

    @Test func paintedFramesStayPlainWithoutColour() {
        let frame: [TermLine] = [[TermSpan("✓ ", .ok), TermSpan("ran", .soft, bold: true)]]
        #expect(TermPaint.frame(frame, palette: .init(depth: .none), raw: false) == "✓ ran\n")
        let painted = TermPaint.frame(frame, palette: .init(depth: .truecolor), raw: true)
        #expect(painted.contains("\u{1B}[38;2;110;231;183m✓ \u{1B}[0m"))
        #expect(painted.contains("\u{1B}[1;38;2;185;185;195mran\u{1B}[0m"))
        #expect(painted.hasSuffix("\u{1B}[K"))
    }

    @Test func theCurrentTabAndTheModePillHaveABackground() {
        let tab: [TermLine] = [[TermSpan(" 1 Glance ", .fg, bold: true, fill: .sel)]]
        #expect(TermPaint.frame(tab, palette: .init(depth: .truecolor), raw: false)
            == "\u{1B}[1;38;2;236;236;241;48;2;31;29;51m 1 Glance \u{1B}[0m\n")
        #expect(TermPaint.frame(tab, palette: .init(depth: .ansi16), raw: false) == "\u{1B}[1;7m 1 Glance \u{1B}[0m\n")
        let faded: [TermLine] = [[TermSpan("x", .fg, faded: true)]]
        #expect(TermPaint.frame(faded, palette: .init(depth: .ansi16), raw: false) == "\u{1B}[2mx\u{1B}[0m\n")
    }
}
