import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVPresentation
import RVTheme
import RVTUI

/// `rv log <run>` named no run, or more than one: what to say on stderr.
struct LogRunNotFound: Error, Equatable {
    var message: String
}

/// `rv log`: the runs on this Mac and what rv stopped in each, from rvd's
/// decision log, or the denial ledger when there is no decision log.
/// `rv log <run>` is one run in full. `rv blocks` is left as it is.
enum LogRun {
    /// `rv log` text or `--json`, for the files under `home`. `columns`
    /// nil keeps every cell whole (piped output). `timed` shows how long
    /// the read took (`[24ms]`); tests leave it off for stable text.
    /// Throws `LogRunNotFound` when `query.run` names no run or several.
    static func output(
        home: HomeDirectory, query: LogQuery, json: Bool, palette: Palette, columns: Int?,
        now: Date = Date(), calendar: Calendar = .current, timed: Bool = false
    ) throws -> String {
        let started = Date()
        let configDirectory = RVPolicyPaths.configDirectory(home: home)
        let records = DenialLedger(configDirectory: configDirectory).records(asOf: now)
        let decisions = decisionLog(configDirectory: configDirectory, now: now)
        let entries = LogSources.entries(ledger: records, decisions: decisions, home: home, leanCuts: query.all)
        let model = LogViewModel(
            entries: entries,
            query: query,
            now: now,
            calendar: calendar,
            windowDays: Int(RVHistory.maxAge / 86_400),
            // Without the decision log the ledger is the source, and at
            // its row cap it holds less than the window.
            coveredFrom: decisions == nil && records.count >= RVHistory.maxRows ? records.map(\.timestamp).min() : nil,
            ledgerOff: entries.isEmpty && DenialLedgerPreferences.isEnabled(inConfigDirectory: configDirectory) == false,
            commandsRecorded: decisions != nil,
            skippedDays: decisions?.skippedDays ?? [],
            firstSave: FirstSaveStore(configDirectory: configDirectory).load()
                .map { LogFirstSave(id: $0.id, receipt: $0.receipt?.text) }
        )
        if let failure = notFound(model, wanted: query.run ?? "", palette: palette) { throw failure }
        if json {
            return try RobotJSON.encode(LogRobotPayload(model), options: .compactISO8601) + "\n"
        }
        let seconds = timed ? Date().timeIntervalSince(started) : nil
        return PrettyWriter.join(
            LogRenderer().render(LogFrame(model: model, columns: columns, seconds: seconds), palette: palette)
        )
    }

    /// `✕ No run zz9 in the last 7 days.` with `rv log` under it, or the
    /// runs a prefix shares; nil when the run was found or none was asked.
    static func notFound(_ model: LogViewModel, wanted: String, palette: Palette) -> LogRunNotFound? {
        let ink = Ink(palette)
        let log = CommandVocabulary.program + " log"
        let shown = DisplayedText.field(wanted)
        switch model.runMatch {
        case .none?:
            return LogRunNotFound(message: ink.error(
                "No run \(shown) in the \(model.spanLabel).",
                label: "Every run:", commands: [log]))
        case .several(let ids)?:
            return LogRunNotFound(message: ink.error(
                "\(shown) starts \(ids.count) runs; name one.",
                commands: ids.map { log + " " + LogViewModel.runWord($0) }))
        case nil, .one?:
            return nil
        }
    }

    /// The ink for `appearance`: the terminal's palette at a TTY, none when
    /// piped (`robot`) or when `NO_COLOR`, `--no-color`, `--plain` or
    /// `TERM=dumb` turned color off (`pretty(colorOffPalette)`).
    static func palette(for appearance: CLIAppearance) -> Palette {
        switch appearance {
        case .robot: colorOffPalette
        case .pretty(let painted): painted
        }
    }

    /// The terminal's width at a TTY; nil (every cell whole) when piped.
    static func columns(stdoutIsTTY: Bool, probe: ThemeProbe) -> Int? {
        stdoutIsTTY ? probe.columns : nil
    }

    /// rvd's stops and would-stops from the window, or nil when there is
    /// no log to read: `decisions.enabled` is false, or this rvd never
    /// wrote one (its directory is missing).
    static func decisionLog(configDirectory: URL, now: Date) -> DecisionLogStops? {
        decisionLog(configDirectory: configDirectory, since: now.addingTimeInterval(-RVHistory.maxAge), now: now)
    }

    /// `decisionLog(configDirectory:now:)` from `since` on.
    static func decisionLog(configDirectory: URL, since: Date, now: Date) -> DecisionLogStops? {
        guard DecisionLog.isEnabled(inConfigDirectory: configDirectory) else { return nil }
        let log = DecisionLog(configDirectory: configDirectory)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: log.directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { return nil }
        return log.stops(since: since, now: now)
    }
}

struct Log: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: CommandVocabulary.Command.log.rawValue,
        abstract: "What rv stopped or would stop, newest first."
    )

    @Argument(help: ArgumentHelp("One run in full: its id, or the start of it (rv log cc8a1).", valueName: "run"))
    var runID: String?

    @Flag(name: .customLong("all"), help: "Every row, judge notes too.")
    var all = false

    @Option(name: .customLong("rule"), help: "Only rules whose id contains this text (e.g. core.git).")
    var rule: String?

    @Option(name: .customLong("host"), help: "Only this agent (e.g. claude).")
    var host: String?

    /// `rv log --week` (the five-word cut) is `rv week`. Right after `log`
    /// the alias table rewrites it before the parser; after another flag
    /// (`rv log --json --week`) it lands here and is handed to `rv week`.
    @Flag(name: .customLong("week"), help: "Your week: the recap rv week prints.")
    var week = false

    @Flag(name: .customLong("card"), help: ArgumentHelp("With --week: also save it as an image.", visibility: .hidden))
    var card = false

    @OptionGroup
    var format: FormatFlags

    func validate() throws {
        if week, all || rule != nil || host != nil || runID != nil {
            throw ValidationError("--week is the weekly recap; it does not go with --all, --rule or --host.")
        }
        if card, week == false {
            throw ValidationError("--card saves the weekly recap; it goes with --week.")
        }
    }

    /// The `rv week` arguments this `rv log --week` stands for.
    var weekArguments: [String] {
        [(card, "--card"), (format.json, "--json"), (format.robot, "--robot"), (format.plain, "--plain"), (format.noColor, "--no-color")]
            .filter(\.0).map(\.1)
    }

    func run() throws {
        if week || runID == "week" {
            try WeekCommand.parse(weekArguments).run()
            return
        }
        let ctx = CommandContext.current(command: CommandVocabulary.Command.log.rawValue, format: format)
        let home = try ctx.requireHome()
        let palette = LogRun.palette(for: ctx.appearance)
        let text: String
        do {
            text = try LogRun.output(
                home: home,
                query: LogQuery(all: all, rule: rule, host: host, run: runID),
                json: ctx.explicitRobot,
                palette: palette,
                columns: LogRun.columns(stdoutIsTTY: ctx.tty.stdoutIsTTY, probe: ctx.probe),
                timed: true
            )
        } catch let failure as LogRunNotFound {
            try ctx.fail(failure.message)
        }
        ctx.writeStdout(text)
    }
}
