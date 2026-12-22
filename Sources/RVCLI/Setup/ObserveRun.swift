#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVPresentation
import RVTheme

/// `rv observe on|off` (18 Dec 2026, for working on rv itself): rv decides
/// every hook call as it would guarding, lets it run, and logs a
/// would-stop with its rule. Nothing is stopped: not rv's own files, not
/// secret files, not commands rv cannot read, not a call rvd is too slow
/// or too down to answer (the hook lets those run and notes them).
///
/// One `guard.observe` key in `config.json` (`HostModeStore`), read by rvd
/// (`ObserveAll`) and by the hook before it asks rvd (`rv.c`). Turning it
/// on takes the owner check at a terminal, as `rv pause` does, so an agent
/// cannot; turning it off tightens and needs nothing. It stays on until
/// turned off.
enum ObserveRun {
    struct StatusDocument: Encodable, Equatable {
        let observing: Bool
        let schema = "rv.observe.v1"
        var since: String? = nil
        var wouldStops: Int? = nil
    }

    static var offCommand: String { "\(CommandVocabulary.Command.observe.invocation) off" }
    private static var onCommand: String { "\(CommandVocabulary.Command.observe.invocation) on" }
    private static var logCommand: String { CommandVocabulary.Command.log.invocation }
    private static var doctorCommand: String { CommandVocabulary.Command.doctor.invocation }
    private static var next: String { CommandVocabulary.Glyph.next.rawValue }
    private static var rvGlyph: String { CommandVocabulary.Glyph.rv.rawValue }
    private static var watched: String { CommandVocabulary.Glyph.watched.rawValue }

    /// How many would-stops `rv observe` lists under its status line.
    static let shownStops = 5

    static func on(
        env: SetupEnvironment,
        requester: HostModeRequester,
        json: Bool = false,
        now: () -> Date = Date.init,
        timeZone: TimeZone = .current,
        authenticate: (String) async throws -> String
    ) async -> SetupOutcome {
        do {
            try SetupRun.requireInstalledCopy(env)
        } catch {
            return failure(CLIErrorLine.text("rv is still guarding: run the installed rv (\(env.rvPath)), not this copy"), exitCode: EX_USAGE)
        }
        if env.managedEnforce(env.home) {
            return failure(CLIErrorLine.text("Organization policy keeps rv guarding this Mac"), exitCode: EX_NOPERM)
        }
        guard requester.atTerminal else {
            return failure(notAtTerminal(requester), exitCode: EX_NOPERM)
        }
        let store = HostModeStore(configDirectory: RVPolicyPaths.configDirectory(home: env.home))
        guard let config = store.readGuardConfig() else {
            return failure(ConfigUnreadableRefusal.message, exitCode: ConfigUnreadableRefusal.exitCode)
        }
        if config.observesAll, observing(env) {
            return status(env, json: json, now: now(), timeZone: timeZone)
        }
        let authorization: String
        do {
            authorization = try await authenticate("let every command run while rv observes")
        } catch {
            return failure(CLIErrorLine.text("Device-owner authentication required; rv is still guarding"), exitCode: EX_NOPERM)
        }
        let since = now()
        do {
            try ConfigChangeAudit.$authorization.withValue(authorization) {
                try store.setObserveAll(since: since)
            }
        } catch let error as ObserveConfigWriteError {
            return writeFailure(error)
        } catch {
            return writeFailure(.unwritable)
        }
        if json {
            return document(StatusDocument(observing: true, since: ClockText.iso(since), wouldStops: 0))
        }
        return SetupOutcome(
            stdout: [
                "\(watched) Observing. rv stops nothing until you turn it off.",
                "  every command   checked as usual, then run",
                "  would-stops     \(logCommand), with the rule and why",
                "  rvd down        commands run unchecked, noted in \(doctorCommand)",
                "\(next) \(offCommand)",
            ].joined(separator: "\n") + "\n",
            exitCode: 0)
    }

    /// Bare `rv observe`: a question, not a change.
    static func status(
        _ env: SetupEnvironment, json: Bool, now: Date = Date(), timeZone: TimeZone = .current,
        ink: Ink = Ink(colorOffPalette), width: Int = 80
    ) -> SetupOutcome {
        guard observing(env), let config = ObserveAllSwitch.config(
            configFile: ObserveAllSwitch.configFile(home: env.home),
            managedDirectory: ManagedPolicyLocation.installedDirectory)
        else {
            if json { return document(StatusDocument(observing: false)) }
            let screen = Screen([
                .header(CommandVocabulary.Command.observe.rawValue, pill: .off, right: "rv is guarding"), .gap,
                .next("Let every command run and log what rv would stop", command: onCommand, owner: true),
            ])
            return SetupOutcome(stdout: screen.render(ink, width: width), exitCode: 0)
        }
        let stops = wouldStops(env, since: config.observeSince, now: now)
        if json {
            return document(StatusDocument(
                observing: true, since: config.observeSince.map(ClockText.iso), wouldStops: stops.count))
        }
        let since = config.observeSince.map {
            "since \(day($0, now: now, timeZone: timeZone))\(ClockText.hourMinute($0, timeZone: timeZone))"
        }
        var screen = Screen([
            .header(CommandVocabulary.Command.observe.rawValue, pill: .watching,
                    right: ([since].compactMap { $0 } + [count(stops.count)]).joined(separator: " · ")),
            .gap,
            .result(.watching, "Observing. rv stops nothing."),
        ])
        if stops.isEmpty == false { screen.blocks.append(.gap) }
        for record in stops.suffix(shownStops).reversed() {
            screen.blocks.append(.text(row(record, home: env.home, timeZone: timeZone)))
        }
        if stops.count > shownStops {
            screen.blocks.append(.raw("  " + ink.detail("\(stops.count - shownStops) more:") + " " + ink.command(logCommand)))
        } else if stops.isEmpty == false {
            screen.blocks.append(.raw("  " + ink.detail("Why each one:") + " " + ink.command(logCommand)))
        }
        screen.blocks += [.gap, .next("Guard again", command: offCommand)]
        return SetupOutcome(stdout: screen.render(ink, width: width), exitCode: 0)
    }

    /// `rv observe off`: guarding again, with what observing saw.
    static func off(_ env: SetupEnvironment, json: Bool = false, now: Date = Date()) -> SetupOutcome {
        let store = HostModeStore(configDirectory: RVPolicyPaths.configDirectory(home: env.home))
        guard let config = store.readGuardConfig() else {
            return failure(ConfigUnreadableRefusal.message, exitCode: ConfigUnreadableRefusal.exitCode)
        }
        guard config.observesAll || config.observeSince != nil else {
            if json { return document(StatusDocument(observing: false)) }
            return SetupOutcome(stdout: "\(rvGlyph) rv is guarding.\n", exitCode: 0)
        }
        let stops = wouldStops(env, since: config.observeSince, now: now)
        do {
            try ConfigChangeAudit.$authorization.withValue(nil) {
                try store.setObserveAll(since: nil)
            }
        } catch let error as ObserveConfigWriteError {
            return writeFailure(error)
        } catch {
            return writeFailure(.unwritable)
        }
        if json { return document(StatusDocument(observing: false, wouldStops: stops.count)) }
        var lines = ["\(CommandVocabulary.Glyph.done.rawValue) \(rvGlyph) rv is guarding again."]
        let touched = stops.filter { touchesRV($0.wouldBe?.rule ?? $0.rule ?? "") }.count
        lines.append("  While observing: \(count(stops.count))" + (touched > 0 ? " · \(touched) touched rv itself" : ""))
        if touched > 0 {
            lines.append("  Check rv is whole:")
            lines.append("\(next) \(doctorCommand)")
        } else if stops.isEmpty == false {
            lines.append("\(next) \(logCommand)")
        }
        return SetupOutcome(stdout: lines.joined(separator: "\n") + "\n", exitCode: 0)
    }

    /// Whether the hook and rvd observe right now: the switch as they read
    /// it (`ObserveAllSwitch`), and no organization policy keeping rv
    /// guarding. Status never says observing when they guard, or the
    /// other way round.
    static func observing(_ env: SetupEnvironment) -> Bool {
        env.observing.everything
    }

    /// `◐ Observing since 21:40 · 12 would-stops`; a start before today
    /// gives its day too (`since 17 Dec 21:40`).
    static func headline(since: Date?, count stops: Int, now: Date, timeZone: TimeZone) -> String {
        let when = since.map { " since \(day($0, now: now, timeZone: timeZone))\(ClockText.hourMinute($0, timeZone: timeZone))" } ?? ""
        return "\(watched) Observing\(when) · \(count(stops)). rv stops nothing."
    }

    /// `17 Dec ` for a date before `now`'s day, else nothing.
    static func day(_ date: Date, now: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard calendar.isDate(date, inSameDayAs: now) == false else { return "" }
        let parts = calendar.dateComponents([.day, .month], from: date)
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        let month = months[min(max((parts.month ?? 1) - 1, 0), 11)]
        return "\(parts.day ?? 1) \(month) "
    }

    static func count(_ stops: Int) -> String {
        stops == 1 ? "1 would-stop" : "\(stops) would-stops"
    }

    /// A logged command or path on one line, redacted again on its way to
    /// the screen: a row an older rv wrote may hold a secret its redactor
    /// did not know. Redacted before it is cut, so no secret is cut in half.
    static func logged(_ record: DecisionRecord, home: HomeDirectory, limit: Int) -> String {
        let what = record.command.map { DecisionRedaction.command($0, home: home) }
            ?? record.path.map { DecisionRedaction.path($0, home: home) } ?? ""
        return DisplayedText.field(what.count > limit ? String(what.prefix(limit - 1)) + "…" : what)
    }

    /// `21:52  claude  sed -i 's/a/b/' run.sh   rv.indeterminate:selfProtection`.
    static func row(_ record: DecisionRecord, home: HomeDirectory, timeZone: TimeZone) -> String {
        let shown = logged(record, home: home, limit: 56)
        let host: String = {
            switch record.host {
            case .tty: "you"
            case .hook(let hook): hook.rawValue
            }
        }()
        let rule = DisplayedText.field(record.wouldBe?.rule ?? record.rule ?? "")
        return "\(ClockText.hourMinute(record.time, timeZone: timeZone))  \(host)  \(shown)   \(rule)"
    }

    /// rv's own protection: self-protection, rv's wiring files, rv's
    /// config dir, the agents' MCP configs rv keeps.
    static func touchesRV(_ rule: String) -> Bool {
        let own = [
            "rv.indeterminate:\(IndeterminateReason.selfProtection.rawValue)",
            RVWiringPaths.ruleID.rawValue,
            "core.secrets:home-rv-config",
            MCPHostConfigPaths.ruleID.rawValue,
        ]
        return own.contains(rule)
    }

    /// The decision log's would-stops since `since` (the lean list's
    /// quiet cuts left out), oldest first. Empty without a decision log.
    static func wouldStops(_ env: SetupEnvironment, since: Date?, now: Date) -> [DecisionRecord] {
        let configDirectory = RVPolicyPaths.configDirectory(home: env.home)
        guard let log = LogRun.decisionLog(configDirectory: configDirectory, now: now) else { return [] }
        return log.records.filter { record in
            guard let wouldBe = record.wouldBe, wouldBe.isLeanCut == false else { return false }
            return since.map { record.time >= $0 } ?? true
        }
    }

    /// Why rv won't ask for Touch ID here, and what the owner does
    /// instead. Only a variable an agent sets for its own commands counts
    /// (`AgentHostMarkers`), so this names it: a person sees which agent
    /// started the shell they typed in.
    static func notAtTerminal(_ requester: HostModeRequester) -> String {
        guard requester.hasTerminal else {
            return "rv observe on needs a terminal to ask for Touch ID or your password, and this has none.\n"
                + "  Run it yourself in a Terminal window:\n"
                + "\(next) \(onCommand)\n"
        }
        let names = requester.markerNames.map { DisplayedText.field($0) }
        let shown = names.isEmpty ? "an agent's variable" : names.joined(separator: ", ")
        let hosts = requester.callingHosts.map(\.agentName).sorted().joined(separator: ", ")
        return "rv observe on won't ask for Touch ID here: \(shown) shows this shell was started by \(hosts.isEmpty ? "an agent" : hosts).\n"
            + "  An agent can't turn observing on. Open a new Terminal window yourself and run:\n"
            + "\(next) \(onCommand)\n"
    }

    private static func document(_ status: StatusDocument) -> SetupOutcome {
        SetupOutcome(stdout: ((try? RobotJSON.encode(status)) ?? "") + "\n", exitCode: 0)
    }

    private static func writeFailure(_ error: ObserveConfigWriteError) -> SetupOutcome {
        switch error {
        case .unreadable:
            return failure(ConfigUnreadableRefusal.message, exitCode: ConfigUnreadableRefusal.exitCode)
        case .unrecorded(let unrecorded):
            return failure(ConfigChangeRefusal.message(command: "observe", unrecorded), exitCode: ConfigChangeRefusal.exitCode)
        case .unwritable:
            return failure(CLIErrorLine.text("rv could not write config.json, so it is still guarding"), exitCode: EX_CANTCREAT)
        }
    }

    private static func failure(_ stderr: String, exitCode: Int32) -> SetupOutcome {
        SetupOutcome(stdout: "", stderr: stderr, exitCode: exitCode)
    }
}
