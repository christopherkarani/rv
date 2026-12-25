#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVTheme

/// `rv pause 10m` (H4, v3 Everyday Magic "Pause, with a seatbelt."): the
/// owner, at a terminal, with the owner check, watches every host instead
/// of blocking for up to an hour; rv comes back on its own.
///
/// The pause is one `guard.pause` window in `config.json` (`HostModeStore`,
/// shared with F3's temporary blocks). Nothing it covers is overwritten, so
/// coming back needs no write and no rvd: every reader resolves the window
/// against the clock (`GuardModeResolution.resolve`), and a window past
/// `GuardWindow.pauseLimit` or with a clock set back before it reads as
/// closed. Agents can never pause: without a terminal no owner check is
/// even shown, and the check itself is what an agent cannot pass.
/// Ending a pause early tightens, so it needs no check.
enum PauseRun {
    /// Shortest and longest pause.
    static let shortest: TimeInterval = 60
    static let longest: TimeInterval = GuardWindow.pauseLimit

    /// `10m`, `30min`, `1h`: whole minutes or hours, 1 minute to 1 hour.
    static func duration(_ text: String) -> TimeInterval? {
        let lowered = text.lowercased()
        let units: [(suffix: String, seconds: TimeInterval)] = [("min", 60), ("m", 60), ("h", 3600)]
        guard let unit = units.first(where: { lowered.hasSuffix($0.suffix) }),
              let count = Int(lowered.dropLast(unit.suffix.count)), count > 0
        else { return nil }
        let seconds = TimeInterval(count) * unit.seconds
        return (shortest...longest).contains(seconds) ? seconds : nil
    }

    /// "10 min" or "1 hour", as the owner check names it.
    static func spoken(_ seconds: TimeInterval) -> String {
        seconds >= 3600 ? "1 hour" : "\(Int(seconds / 60)) min"
    }

    struct StatusDocument: Encodable, Equatable {
        let paused: Bool
        let schema = "rv.pause.v1"
        var until: String? = nil
    }

    /// The countdown line: `◐ Paused until 14:22 · 8 min left`.
    static func pausedLine(_ window: GuardWindow, now: Date, timeZone: TimeZone) -> String {
        "\(CommandVocabulary.Glyph.watched.rawValue) Paused until "
            + "\(ClockText.hourMinute(window.until, timeZone: timeZone)) · "
            + ClockText.minutesLeft(window.secondsLeft(at: now))
    }

    private static var endCommand: String { "\(CommandVocabulary.Command.pause.invocation) --end" }
    private static var pauseCommand: String { "\(CommandVocabulary.Command.pause.invocation) 10m" }
    private static var next: String { CommandVocabulary.Glyph.next.rawValue }
    private static var rvGlyph: String { CommandVocabulary.Glyph.rv.rawValue }

    /// Pauses for `seconds`. `authenticate` is the owner check; it runs only at a
    /// terminal and only after every refusal that needs no owner.
    static func pause(
        for seconds: TimeInterval,
        env: SetupEnvironment,
        requester: HostModeRequester,
        now: () -> Date = Date.init,
        timeZone: TimeZone = .current,
        authenticate: (String) async throws -> OwnerApproval
    ) async -> SetupOutcome {
        do {
            try SetupRun.requireInstalledCopy(env)
        } catch {
            return failure(CLIErrorLine.text("rv was not paused: run the installed rv (\(env.rvPath)), not this copy"), exitCode: EX_USAGE)
        }
        if env.managedEnforce(env.home) {
            return failure(CLIErrorLine.text("Organization policy keeps rv guarding this Mac, so it was not paused"), exitCode: EX_NOPERM)
        }
        guard requester.atTerminal else {
            return failure(
                "rv pause needs you at your terminal with Touch ID or your password; an agent can't pause rv\n",
                exitCode: EX_NOPERM)
        }
        let store = HostModeStore(configDirectory: RVPolicyPaths.configDirectory(home: env.home))
        // Refuse a file no writer may rewrite before asking the owner.
        guard store.readGuardConfig() != nil else {
            return failure(ConfigUnreadableRefusal.message, exitCode: ConfigUnreadableRefusal.exitCode)
        }
        let approval: OwnerApproval
        do {
            approval = try await authenticate("pause rv for \(spoken(seconds))")
        } catch {
            return failure(CLIErrorLine.text("Device-owner authentication required; rv was not paused"), exitCode: EX_NOPERM)
        }
        // The window starts after the owner answered, so a slow prompt
        // never eats into the pause.
        let window = GuardWindow(startingAt: now(), lasting: seconds)
        do {
            try store.savePause(window, by: .owner(approval))
        } catch {
            return writeFailure(error)
        }
        return SetupOutcome(
            stdout: [
                "\(CommandVocabulary.Glyph.watched.rawValue) Paused until \(ClockText.hourMinute(window.until, timeZone: timeZone)).",
                "  still stopped   rm -rf ~ and /, secret files (.env, keys), rv's own files",
                "  rv comes back on its own. To come back now:",
                "\(next) \(endCommand)",
            ].joined(separator: "\n") + "\n",
            exitCode: 0)
    }

    /// Bare `rv pause`: a question, not a change. The countdown while
    /// paused, else that rv is guarding.
    static func status(
        _ env: SetupEnvironment, json: Bool, now: Date = Date(), timeZone: TimeZone = .current,
        ink: Ink = Ink(colorOffPalette), width: Int = 80
    ) -> SetupOutcome {
        let word = CommandVocabulary.Command.pause.rawValue
        let config = GuardConfig.read(home: env.home)
        let open = config.activePause(at: now)
        if json {
            let document = StatusDocument(paused: open != nil, until: open.map { ClockText.iso($0.until) })
            return SetupOutcome(stdout: ((try? RobotJSON.encode(document)) ?? "") + "\n", exitCode: 0)
        }
        if let open {
            let until = ClockText.hourMinute(open.until, timeZone: timeZone)
            let screen = Screen([
                .header(word, pill: .watching, right: "until \(until) · " + ClockText.minutesLeft(open.secondsLeft(at: now))),
                .gap,
                .result(.watching, "Paused until \(until). rv comes back on its own."),
                .gap,
                .next("Come back now", command: endCommand),
            ])
            return SetupOutcome(stdout: screen.render(ink, width: width), exitCode: 0)
        }
        let standing = env.observing.isMachineWide ? "rv is observing" : "rv is guarding"
        if let ended = config.pause, ended.until <= now, ended.isOpen(at: ended.from, limit: GuardWindow.pauseLimit) {
            let screen = Screen([
                .header(word, pill: .off, right: standing), .gap,
                .result(.done, "rv is back. It was paused until \(ClockText.hourMinute(ended.until, timeZone: timeZone))."),
            ])
            return SetupOutcome(stdout: screen.render(ink, width: width), exitCode: 0)
        }
        let screen = Screen([
            .header(word, pill: .off, right: standing), .gap,
            .next("Pause it for ten minutes", command: pauseCommand, owner: true),
        ])
        return SetupOutcome(stdout: screen.render(ink, width: width), exitCode: 0)
    }

    /// `rv pause --end`: back now. A tightening, so no owner check; any
    /// pause record, open or not, is removed.
    static func end(
        _ env: SetupEnvironment, json: Bool = false, now: Date = Date(), timeZone: TimeZone = .current
    ) -> SetupOutcome {
        let back = (try? RobotJSON.encode(StatusDocument(paused: false))).map { $0 + "\n" } ?? ""
        let store = HostModeStore(configDirectory: RVPolicyPaths.configDirectory(home: env.home))
        guard let config = store.readGuardConfig() else {
            return failure(ConfigUnreadableRefusal.message, exitCode: ConfigUnreadableRefusal.exitCode)
        }
        guard config.pause != nil else {
            return SetupOutcome(stdout: json ? back : "\(rvGlyph) rv is guarding.\n", exitCode: 0)
        }
        do {
            try store.clearPause()
        } catch {
            return failure(
                endFailure(error, open: config.activePause(at: now), timeZone: timeZone),
                exitCode: (error as? ConfigChangeUnrecorded).map { ConfigChangeRefusal.exitCode($0.reason) } ?? EX_CANTCREAT)
        }
        if json { return SetupOutcome(stdout: back, exitCode: 0) }
        return SetupOutcome(stdout: "\(CommandVocabulary.Glyph.done.rawValue) \(rvGlyph) rv is back.\n", exitCode: 0)
    }

    /// `rv pause --end` could not write: whether rv is still paused, which
    /// is what the person asked about. `open`: the pause still running.
    static func endFailure(_ error: any Error, open: GuardWindow?, timeZone: TimeZone = .current) -> String {
        let why = (error as? ConfigChangeUnrecorded).map { ConfigChangeRefusal.why($0.reason) }
            ?? "rv could not write config.json"
        guard let open else {
            return CLIErrorLine.text("rv is guarding, the pause had already ended, but its record is still there: \(why)")
        }
        return CLIErrorLine.text(
            "rv is still paused: \(why)",
            detail: ["the pause ends on its own at \(ClockText.hourMinute(open.until, timeZone: timeZone))"])
    }

    private static func writeFailure(_ error: Error) -> SetupOutcome {
        switch error {
        case OwnerConfigWriteError.unreadable:
            return failure(ConfigUnreadableRefusal.message, exitCode: ConfigUnreadableRefusal.exitCode)
        case let unrecorded as ConfigChangeUnrecorded:
            return failure(ConfigChangeRefusal.message(command: "pause", unrecorded), exitCode: ConfigChangeRefusal.exitCode(unrecorded.reason))
        default:
            return failure(CLIErrorLine.text("rv could not write config.json, so it was not paused"), exitCode: EX_CANTCREAT)
        }
    }

    private static func failure(_ stderr: String, exitCode: Int32) -> SetupOutcome {
        SetupOutcome(stdout: "", stderr: stderr, exitCode: exitCode)
    }
}
