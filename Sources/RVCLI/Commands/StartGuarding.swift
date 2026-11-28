import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVService

/// Bare `rv guard` (C6, v2 Reimagined scene 06): what guarding would have
/// changed over the week, then one word to guard every watched agent.
///
/// Behind `StartGuardingGate`. While the Laya judge is in shadow (the
/// default), or the person is not the owner at a terminal, the gate is
/// closed and bare `rv guard` is what it always was: the "needs an agent"
/// line, exit 64. Nothing here mentions the judge.
///
/// The flip asks the owner once (Touch ID or the login password, or the
/// local confirmation with rvd down), then sets each agent to `block`
/// through `HostModeRun.setMode`, the same path as `rv guard <agent>`.
public enum StartGuarding {
    /// Only bare `rv guard`: any other word or flag goes to the alias.
    public static func matches(_ arguments: [String]) -> Bool {
        arguments == [CommandVocabulary.Alias.guard.rawValue]
    }

    /// The gate, read from this Mac: a closed gate reads only the config
    /// and the terminal, never the logs.
    static func verdict(
        home: HomeDirectory, requester: HostModeRequester, now: Date = Date(), calendar: Calendar = .current
    ) -> StartGuardingGate.Verdict {
        let config = GuardConfig.read(home: home)
        if let closed = StartGuardingGate.precheck(judgeMode: config.judgeMode, ownerAtTerminal: requester.atTerminal) {
            return .closed(closed)
        }
        let configDirectory = RVPolicyPaths.configDirectory(home: home)
        let environment = CLIProcess.environment()
        let agents = StatusRun.wiredAgents(
            home: home, paths: OwnedPaths(home: home),
            pathEntries: (environment["PATH"] ?? "").split(separator: ":").map(String.init),
            fileManager: .default)
        let week = WeekRun.tally(configDirectory: configDirectory, home: home, now: now, calendar: calendar)
        let overrides = AuditLedger(configDirectory: configDirectory).events(AuditFilter(
            since: week.window.start, kinds: [AuditEventKind.commandOverride.rawValue]))
        return StartGuardingGate.evaluate(
            judgeMode: config.judgeMode, ownerAtTerminal: requester.atTerminal,
            organizationPinsEnforce: ManagedGate.pinsEnforce(home: home),
            paused: config.activePause(at: now) != nil,
            watching: agents.filter { $0.value == .observe }.map(\.key),
            week: week, unlocked: StartGuardingGate.unlocks(in: overrides, since: week.window.start))
    }

    /// Runs bare `rv guard` when the gate is open and returns its exit
    /// code; nil when closed, so the caller answers as before.
    public static func run() async -> Int32? {
        guard let home = CLIProcess.home() else { return nil }
        let requester = HostModeRequester.live()
        guard case .offer(let offer) = verdict(home: home, requester: requester) else { return nil }
        let out = CommandContext.writeStdout
        out(StartGuardingText.card(offer))
        out(StartGuardingText.question(offer))
        let answer = (readLine() ?? "n").trimmingCharacters(in: .whitespaces).lowercased()
        guard answer.isEmpty || answer == "y" || answer == "yes" else {
            out("  Nothing changed.\n")
            return 0
        }
        // The owner said yes: from here a failure is a real error, never
        // the closed gate's "needs an agent" line.
        guard let env = SetupEnvironment.live() else {
            CommandContext.writeStderr(CommandContext.homeMissingText(command: CommandVocabulary.Alias.guard.rawValue))
            CommandContext.writeStderr("  Nothing changed.\n")
            return 1
        }
        guard let first = offer.agents.first else {
            out("  Nothing changed.\n")
            return 0
        }
        do {
            try await CLIOwnerAuth.requireAuthenticatedOrLocalWhenDaemonDown(
                reason: "Authenticate to guard \(StartGuardingText.names(offer.agents)).",
                action: .hostMode(.block, host: first))
        } catch {
            CommandContext.writeStderr("rv guard: the owner check did not pass, so nothing changed.\n")
            return OwnerConfirmation.refusalExitCode
        }
        var guarded: [HookHost] = []
        for host in offer.agents {
            // The owner checked once, for the agents the card named.
            let outcome = await HostModeRun.setMode(
                .block, for: host, env: env, json: false, requester: requester, authenticate: {})
            guard outcome.exitCode == 0 else {
                if guarded.isEmpty == false { out(StartGuardingText.done(guarded)) }
                CommandContext.writeStderr(outcome.stderr)
                return outcome.exitCode
            }
            guarded.append(host)
        }
        out(StartGuardingText.done(guarded))
        out(StartGuardingText.always)
        return 0
    }
}

/// The words of the start-guarding card, from one `StartGuardingOffer`.
///
///       In the last 7 days, rv checked 3,912 commands.
///
///       would stop     ███████████  11   git 6 · files 5
///       you unlocked   ████████      8
///
///       Guard Claude Code, Codex and Cursor?  [Y/n] y
///       ✓ Guarding 3 agents.   undo any time: rv watch <agent>
///
///       Always stopped, in every mode: rm -rf ~ and /, rv's own files.
enum StartGuardingText {
    /// Longest bar, in cells.
    static let maxBar = 24

    static func card(_ offer: StartGuardingOffer) -> String {
        let checked = NewsReport.number(offer.commandsChecked)
        var rows: [(label: String, count: Int, note: String)] = [
            ("would stop", offer.wouldStop, packs(offer.wouldStopByPack)),
        ]
        if offer.unlocked > 0 { rows.append(("you unlocked", offer.unlocked, "")) }
        let barWidth = rows.map { min($0.count, maxBar) }.max() ?? 0
        let countWidth = rows.map { NewsReport.number($0.count).count }.max() ?? 1
        var lines = [
            "",
            "  In the last \(offer.days) days, rv checked \(checked) \(offer.commandsChecked == 1 ? "command" : "commands").",
            "",
        ]
        for row in rows {
            let bar = String(repeating: "█", count: min(row.count, maxBar))
            let number = NewsReport.number(row.count)
            var line = "  " + row.label.padding(toLength: 15, withPad: " ", startingAt: 0)
                + bar + String(repeating: " ", count: barWidth - bar.count + 2)
                + String(repeating: " ", count: countWidth - number.count) + number
            if row.note.isEmpty == false { line += "   " + row.note }
            lines.append(line)
        }
        lines.append("")
        return lines.joined(separator: "\n") + "\n"
    }

    /// `  Guard Claude Code, Codex and Cursor?  [Y/n] `, no newline.
    static func question(_ offer: StartGuardingOffer) -> String {
        "  Guard \(names(offer.agents))?  [Y/n] "
    }

    /// `  ✓ Guarding 3 agents.   undo any time: rv watch claude`.
    static func done(_ agents: [HookHost]) -> String {
        let undo = agents.count == 1
            ? "\(CommandVocabulary.Alias.watch.invocation) \(agents[0].rawValue)"
            : CommandVocabulary.Alias.watch.spelling.replacingOccurrences(of: CommandVocabulary.Alias.hostSlot, with: "<agent>")
        let what = agents.count == 1 ? WeekReport.agentName(agents[0].rawValue) : "\(agents.count) agents"
        return "  \(CommandVocabulary.Glyph.done.rawValue) Guarding \(what).   undo any time: \(undo)\n"
    }

    static let always = "\n  Always stopped, in every mode: rm -rf ~ and /, rv's own files.\n"

    /// `Claude Code, Codex and Cursor`.
    static func names(_ agents: [HookHost]) -> String {
        let names = agents.map { WeekReport.agentName($0.rawValue) }
        guard names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + (names.last ?? "")
    }

    /// `git 6 · files 5`: the top two packs, by their short names.
    static func packs(_ packs: [StartGuardingOffer.PackCount]) -> String {
        packs.prefix(2).map { "\(shortName($0.pack)) \($0.count)" }.joined(separator: " · ")
    }

    /// `core.git` → `git`, `core.filesystem` → `files`, `database.redis` → `redis`.
    static func shortName(_ pack: String) -> String {
        let last = pack.split(separator: ".").last.map(String.init) ?? pack
        return last == "filesystem" ? "files" : DisplayedText.field(last)
    }
}
