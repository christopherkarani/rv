import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVPresentation
import RVTheme
import Testing
@testable import RVCLI
import ArgumentParser

/// `rv week` (J2 printout): the frame's lines, honest gaps, JSON and card.
@Suite("rv week")
struct WeekCommandTests {
    /// Saturday 2026-11-28 15:00 UTC.
    static let now = Date(timeIntervalSince1970: 1_795_878_000)

    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    static func time(_ text: String) -> Date {
        try! Date(text, strategy: Date.ISO8601FormatStyle())
    }

    /// The v2 scene 12 week, as a tally.
    static var fullWeek: WeekTally {
        var tally = WeekTally(decisions: [], audit: [], now: now, calendar: utc)
        tally.commandsChecked = 3_912
        tally.stopped = 4
        tally.wouldStop = 7
        tally.busiestAgent = .init(host: "claude", commands: 2_777, percent: 71)
        tally.riskiestHabit = .init(rule: "core.git:push-force", count: 4, stopped: 1, wouldStop: 3, last: now)
        tally.closestCall = .init(
            time: time("2026-11-26T02:14:00Z"), host: "claude", rule: "core.filesystem:rm-rf-parent",
            what: "rm -rf ./build ../")
        tally.quietestDay = time("2026-11-22T00:00:00Z")
        return tally
    }

    @Test("the full week reads as the frame")
    func frame() {
        let text = WeekReport(tally: Self.fullWeek, calendar: Self.utc).text()
        #expect(text == """
            ◆ rv week · Nov 22 – 28

                 3,912   commands checked
                    11   times rv stepped in

              Busiest agent    Claude Code 71%
              Riskiest habit   core.git:push-force ×4 · see rv rule
              Closest call     rm -rf ./build ../ Thu 02:14
              Quietest day     Sunday

            > Save it as an image: rv log --week --card

            """)
        // In colour the header is ◆ rv, the word, and the range at the right edge.
        let ink = Ink(Palette(for: ColorCapability(colorsEnabled: true)))
        let painted = WeekReport(tally: Self.fullWeek, calendar: Self.utc).text(ink: ink)
        #expect(painted.hasPrefix(ink.header("week", right: "Nov 22 – 28", width: WeekReport.headerWidth) + "\n"))
    }

    @Test("without a decision log, only what the audit log backs")
    func auditOnly() {
        var tally = WeekTally(decisions: nil, audit: [], now: Self.now, calendar: Self.utc)
        tally.stopped = 1
        let text = WeekReport(tally: tally, calendar: Self.utc).text()
        #expect(text == """
            ◆ rv week · Nov 22 – 28

                     1   time rv stepped in

            > Save it as an image: rv log --week --card

            """)
        #expect(text.contains("commands checked") == false)
        #expect(text.contains("things lost") == false)
    }

    @Test("a range across months names both")
    func monthRange() {
        let window = DateInterval(start: Self.time("2026-11-29T00:00:00Z"), end: Self.time("2026-12-05T10:00:00Z"))
        #expect(WeekReport.range(window, calendar: Self.utc) == "Nov 29 – Dec 5")
    }

    @Test("a long command is clipped, and control characters never reach the terminal")
    func clipped() {
        var tally = Self.fullWeek
        tally.closestCall?.what = "rm -rf \u{1B}[2J" + String(repeating: "x", count: 80)
        let line = WeekReport(tally: tally, calendar: Self.utc).detailLines.first { $0.contains("Closest call") }
        #expect(line?.contains("\u{1B}") == false)
        #expect(line?.contains("…") == true)
    }

    @Test("--json is rv.week.v1, with null for what rv cannot count")
    func robot() throws {
        let tally = WeekTally(decisions: nil, audit: [], now: Self.now, calendar: Self.utc)
        let json = try RobotJSON.encode(WeekReport(tally: tally, calendar: Self.utc).robot, options: .compactISO8601)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(object["schema"] as? String == "rv.week.v1")
        #expect(object["commands_checked"] is NSNull)
        #expect(object["things_lost"] is NSNull)
        #expect(object["riskiest_habit"] is NSNull)
        #expect(object["stepped_in"] as? Int == 0)
        #expect(object["window_start"] as? String == "2026-11-22T00:00:00Z")
    }

    @Test("--json carries every line of a full week")
    func robotFull() throws {
        let json = try RobotJSON.encode(WeekReport(tally: Self.fullWeek, calendar: Self.utc).robot, options: .compactISO8601)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(object["commands_checked"] as? Int == 3_912)
        #expect((object["busiest_agent"] as? [String: Any])?["percent"] as? Int == 71)
        #expect((object["riskiest_habit"] as? [String: Any])?["would_stop"] as? Int == 3)
        #expect((object["closest_call"] as? [String: Any])?["what"] as? String == "rm -rf ./build ../")
        #expect(object["quietest_day"] as? String == "2026-11-22")
    }

    @Test("the card is the printout as SVG, escaped, without the --card hint")
    func card() {
        var tally = Self.fullWeek
        tally.closestCall?.what = "echo <b>&\"x\""
        let report = WeekReport(tally: tally, calendar: Self.utc)
        #expect(report.cardFileName == "rv-week-2026-11-28.svg")
        let svg = report.card
        #expect(svg.hasPrefix("<svg xmlns=\"http://www.w3.org/2000/svg\""))
        #expect(svg.contains("◆</tspan> rv week · Nov 22 – 28"))
        #expect(svg.contains("3,912"))
        #expect(svg.contains("echo &lt;b&gt;&amp;&quot;x&quot;"))
        #expect(svg.contains("<b>") == false)
        #expect(svg.contains("--card") == false)
    }

    @Test("saving the card says so in place of the hint")
    func savedLine() {
        let text = WeekReport(tally: Self.fullWeek, calendar: Self.utc).text(saved: "rv-week-2026-11-28.svg")
        #expect(text.hasSuffix("\n✓ Saved rv-week-2026-11-28.svg\n"))
        #expect(text.contains("--card") == false)
    }

    @Test("reads the decision log and writes nothing")
    func readsLogReadOnly() throws {
        let home = try isolatedHome()
        let config = RVPolicyPaths.configDirectory(home: home)
        let log = DecisionLog(configDirectory: config)
        log.append(DecisionRecord(time: Self.now.addingTimeInterval(-60), verdict: .allowed, host: .hook(.claude),
                                  tool: .bash, command: "ls"), now: Self.now, prunes: false)
        let before = try EverydayFiles.snapshot(home)
        let tally = WeekRun.tally(configDirectory: config, home: home, now: Self.now, calendar: Self.utc)
        #expect(tally.commandsChecked == 1)
        #expect(tally.thingsLost == nil)
        #expect(try EverydayFiles.snapshot(home) == before)
    }

    @Test("no decision log: commands checked is not counted")
    func noLog() throws {
        let home = try isolatedHome()
        let tally = WeekRun.tally(
            configDirectory: RVPolicyPaths.configDirectory(home: home), home: home, now: Self.now, calendar: Self.utc)
        #expect(tally.commandsChecked == nil)
    }

    @Test("skipped days are named after the details, and in the JSON")
    func skipped() throws {
        var tally = Self.fullWeek
        tally.skippedDays = ["2026-11-24"]
        let report = WeekReport(tally: tally, calendar: Self.utc)
        #expect(report.text().contains(
            "\n\n  Skipped 1 decision-log day rv could not read (2026-11-24): counts may be short.\n\n> Save it as an image: rv log --week --card"))
        let json = try RobotJSON.encode(report.robot, options: .compactISO8601)
        #expect(json.contains(#""skipped_days":["2026-11-24"]"#))
    }

    @Test("the card file is owner-only and never written over")
    func cardFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rv-card-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("rv-week-2026-11-28.svg")
        #expect(WeekCard.write("<svg/>", to: file))
        let mode = try #require(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int)
        #expect(mode & 0o777 == 0o600)
        #expect(WeekCard.write("<svg>other</svg>", to: file) == false)
        #expect(try String(contentsOf: file, encoding: .utf8) == "<svg/>")
    }

    @Test("the card is never saved inside rv's config folder")
    func cardNotInConfig() throws {
        let home = try isolatedHome()
        let config = RVPolicyPaths.configDirectory(home: home)
        try FileManager.default.createDirectory(at: config.appendingPathComponent("decisions"), withIntermediateDirectories: true)
        #expect(WeekCard.isInside(config, config))
        #expect(WeekCard.isInside(config.appendingPathComponent("decisions"), config))
        #expect(WeekCard.isInside(URL(fileURLWithPath: home.rawValue), config) == false)
        #expect(WeekCard.isInside(URL(fileURLWithPath: config.path + "-other"), config) == false)
    }

    @Test("--card with --json is a usage error")
    func cardWithJSON() throws {
        #expect(throws: (any Error).self) { try WeekCommand.parse(["--card", "--json"]) }
        _ = try WeekCommand.parse(["--card"])
        _ = try WeekCommand.parse(["--json"])
    }

    @Test("rv week is registered: vocabulary, parser, help page, rv help all")
    func registered() throws {
        #expect(CommandVocabulary.Command.week.invocation == "rv week")
        #expect(HelpDispatch.topic(arguments: ["week", "--help"]) == .week)
        #expect(HelpDispatch.topic(arguments: ["help", "week"]) == .week)
        let all = HelpCatalog.all.sections.flatMap(\.rows).flatMap(HelpCatalog.commands)
        #expect(all.contains("week"))
        // The five-word cut: `rv log --week` is its new name.
        #expect(CommandVocabulary.expand(["log", "--week", "--card"]) == .expanded(["week", "--card"]))
        #expect(HelpDispatch.topic(arguments: CommandAlias.expanded(["log", "--week", "--help"])) == .week)
        // After another flag the alias cannot fire; rv log hands it on.
        let late = try #require(try RV.parseAsRoot(["log", "--json", "--week"]) as? Log)
        #expect(late.week && late.weekArguments == ["--json"])
        let card = try #require(try RV.parseAsRoot(["log", "--plain", "--week", "--card"]) as? Log)
        #expect(card.weekArguments == ["--card", "--plain"])
        #expect(throws: (any Error).self) { _ = try RV.parseAsRoot(["log", "--all", "--week"]) }
        #expect(throws: (any Error).self) { _ = try RV.parseAsRoot(["log", "--card"]) }
    }
}

/// Bare `rv`'s Monday nudge (`week.recap`).
@Suite("rv week Monday nudge")
struct WeekRecapNudgeTests {
    /// Monday 2026-11-23 09:00 UTC, and the Tuesday after.
    static let monday = Date(timeIntervalSince1970: 1_795_424_400)
    static let tuesday = monday.addingTimeInterval(86_400)

    static func next(recap: Bool, at now: Date) -> String {
        let inputs = StatusInputs(
            version: "0.3.0", service: .running, agents: [.claude: .observe], events: [],
            secrets: 0, consoleConnected: false, weekRecap: recap)
        let model = StatusViewModel(inputs, now: now, calendar: WeekCommandTests.utc)
        return model.next.command
    }

    @Test("only on a Monday, and only once the owner opted in")
    func monday() {
        #expect(Self.next(recap: true, at: Self.monday) == "rv log --week")
        #expect(Self.next(recap: false, at: Self.monday) != "rv log --week")
        #expect(Self.next(recap: true, at: Self.tuesday) != "rv log --week")
    }
}
