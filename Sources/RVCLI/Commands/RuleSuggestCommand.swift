import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVService
import RVTheme

/// `rv rule suggest`: up to three rules the last seven days of rvd's
/// decision log say would have saved friction, each with its evidence and
/// the one command that applies it. It only reads: nothing applies until
/// someone runs that command, which goes through the path rv already has
/// (`rv rule` for a stricter rule; `rv allowlist add-command`, the owner's
/// at a terminal and an agent's proposal, for an exact allow). Reading is
/// fine for agents.
struct RuleSuggest: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "suggest",
        abstract: "Rules your last 7 days suggest; applies nothing."
    )

    @OptionGroup
    var format: FormatFlags

    func run() async throws {
        let ctx = CommandContext.current(command: "\(RuleCommand.name) suggest", format: format)
        let home = try ctx.requireHome()
        let workspace = URL(fileURLWithPath: CLIProcess.workspacePath(), isDirectory: true)
        let suggestions = RuleSuggestRun.suggestions(home: home, workspace: workspace, now: Date())
        if ctx.explicitRobot {
            ctx.writeStdout(try RobotJSON.encode(RuleSuggestRobot(suggestions)) + "\n")
            return
        }
        ctx.writeStdout(RuleSuggestText.render(suggestions, palette: LogRun.palette(for: ctx.appearance)))
    }
}

/// The shell: reads the decision log and the saved rules, hands them to
/// the pure core.
enum RuleSuggestRun {
    /// Nil when there is no decision log to read (`decisions.enabled` is
    /// false, or rvd never wrote one).
    static func suggestions(home: HomeDirectory, workspace: URL, now: Date) -> [RuleSuggestion]? {
        let configDirectory = RVPolicyPaths.configDirectory(home: home)
        guard let activity = activity(configDirectory: configDirectory, now: now) else { return nil }
        let tally = SuggestionEvidence(records: activity.records, home: home)
        let entries = allowlistEntries(home: home, workspace: workspace, now: now)
        // An unscoped entry covers the command everywhere; a scoped one only
        // when the evidence's folder resolves inside its repo.
        let everywhere = Set(entries.filter { $0.workspace == nil }.map(\.view))
        let scoped = entries.filter { $0.workspace != nil }
        return RuleSuggestions.suggest(
            from: tally, existing: existingStops(home: home, workspace: workspace, now: now),
            allowlisted: everywhere,
            covered: { key in
                let view = EvaluationWorld.matchingView(of: ShellCommand(rawValue: key.command)).rawValue
                let candidates = scoped.filter { $0.view == view }
                guard candidates.isEmpty == false,
                      let folder = AllowlistWorkspace.canonical(AllowlistScope.expandingHome(key.folder, home: home.rawValue))
                else { return false }
                return candidates.contains { AllowlistWorkspace.contains($0.workspace, canonicalCwd: folder) }
            },
            verdict: CommandReading.allPacks(), home: home)
    }

    /// Live exact-command allowlist entries: the matching view and scope.
    static func allowlistEntries(home: HomeDirectory, workspace: URL, now: Date) -> [(view: String, workspace: String?)] {
        let store = AllowlistStore(baseDirectory: RVPolicyPaths.configDirectory(home: home))
        guard case .ok(let entries) = store.loadForValidate(workspacePath: workspace.path) else { return [] }
        return entries.compactMap { entry in
            guard entry.isActive(at: now), case .exactCommand(let view) = entry.selector else { return nil }
            return (view.rawValue, entry.workspace)
        }
    }

    /// The window `rv log` reads, with the owner's allow-onces too.
    static func activity(configDirectory: URL, now: Date) -> DecisionLogStops? {
        guard DecisionLog.isEnabled(inConfigDirectory: configDirectory) else { return nil }
        let log = DecisionLog(configDirectory: configDirectory)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: log.directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { return nil }
        return log.activity(since: now.addingTimeInterval(-RVHistory.maxAge), now: now)
    }

    /// Live stop rules already saved, machine and this repo: a stricter
    /// rule they already make is not suggested again.
    static func existingStops(home: HomeDirectory, workspace: URL, now: Date) -> [PolicyPredicate] {
        let session = PolicyWorkspace(home: home, workspace: workspace)
        let documents = [try? session.loadMachineDocument(), try? session.loadRepoDocument()].compactMap { $0 }
        return documents.flatMap(\.rules).filter { $0.verdict != .allow && $0.isLive(at: now) }.map(\.predicate)
    }
}

/// The words `rv rule suggest` prints. Pure. Only each block's leading
/// glyph is coloured, and only when `palette` has colour (a TTY, with no
/// `NO_COLOR`, `TERM=dumb` or `CI`).
enum RuleSuggestText {
    static func render(_ suggestions: [RuleSuggestion]?, palette: Palette) -> String {
        let rv = paint(CommandVocabulary.Glyph.rv.rawValue, palette.heading, palette)
        guard let suggestions else {
            return "  \(rv) rv has no decision log to read yet. Suggestions start once rvd has a week of it.\n"
        }
        guard suggestions.isEmpty == false else {
            return "  \(rv) Nothing to suggest from your last 7 days.\n"
        }
        var text = "\n  \(rv) Suggested from your last 7 days\n"
        for suggestion in suggestions {
            text += "\n" + block(suggestion, palette: palette)
        }
        text += "\n  Nothing changes until you run one. A stricter rule saves at once;"
            + " an allow asks for Touch ID or your password.\n"
        return text
    }

    static func block(_ suggestion: RuleSuggestion, palette: Palette) -> String {
        let next = CommandVocabulary.Glyph.next.rawValue
        switch suggestion {
        case .allowExactly(let allow):
            let glyph = paint(CommandVocabulary.Glyph.done.rawValue, palette.allow, palette)
            let stopped = allow.stopped > 0 ? " It was stopped \(times(allow.stopped))." : ""
            return "  \(glyph) allow exactly \(DisplayedText.field(allow.command))\n"
                + "    rv's log shows \(allow.ownerAllowed) unlock\(allow.ownerAllowed == 1 ? "" : "s") this week in \(DisplayedText.field(allow.folder)).\(stopped)\n"
                + "    Only this exact command, only in this folder.\n"
                + "    \(next) \(applyCommand(allow))\n"
        case .never(let never):
            let glyph = paint(CommandVocabulary.Glyph.stopped.rawValue, palette.deny, palette)
            let who = never.hosts.isEmpty ? "" : " (\(never.hosts.map(DisplayedText.field).joined(separator: ", ")))"
            return "  \(glyph) never \(DisplayedText.field(never.covers))\n"
                + "    Watch mode let \(DisplayedText.field(never.command)) run; guarding would have stopped it "
                + "\(times(never.wouldStop)) this week in \(DisplayedText.field(never.folder))\(who).\n"
                + "    \(next) \(applyCommand(never))\n"
        }
    }

    /// `rv allowlist add-command`, the exact command quoted for a shell.
    /// `LoosenFloor` lets through only commands with nothing a shell
    /// expands inside double quotes; the approval escape keeps it so.
    static func applyCommand(_ allow: RuleSuggestion.Allow) -> String {
        let plain = plainPath(allow.folder)
        let reason = "unlocked \(allow.ownerAllowed) times this week" + (plain ? " in \(allow.folder)" : "")
        // The core only suggests a plain folder. Were one not, the scope
        // is still never dropped: `--here` limits it to where it is run.
        let scope = plain ? " --workspace \"\(allow.folder)\"" : " --here"
        return "\(CommandVocabulary.Command.allowlist.invocation) add-command "
            + "\"\(DisplayedText.approvalField(allow.command))\"\(scope) --reason \"\(DisplayedText.approvalField(reason))\""
    }

    static func applyCommand(_ never: RuleSuggestion.Never) -> String {
        "\(CommandVocabulary.Command.rule.invocation) \"\(DisplayedText.approvalField(never.sentence))\""
    }

    static func times(_ count: Int) -> String {
        "\(count)×"
    }

    /// Only plain path characters (letters, digits, `/ . _ - ~` and space):
    /// anything else and the folder is left out of the reason.
    static func plainPath(_ text: String) -> Bool {
        text.isEmpty == false && text.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "/._-~ ".unicodeScalars.contains(scalar))
        }
    }

    static func paint(_ text: String, _ ink: String, _ palette: Palette) -> String {
        palette.colorsEnabled ? ink + text + palette.reset : text
    }
}

/// `rv rule suggest --json`.
struct RuleSuggestRobot: Encodable {
    struct Row: Encodable {
        var kind: String
        var command: String
        var folder: String
        var rule: String
        var ownerUnlocked: Int?
        var stopped: Int?
        var wouldStop: Int?
        var apply: String

        enum CodingKeys: String, CodingKey {
            case kind, command, folder, rule, stopped, apply
            case ownerUnlocked = "owner_unlocked"
            case wouldStop = "would_stop"
        }
    }

    /// False when there is no decision log to read.
    var logRead: Bool
    var suggestions: [Row]

    enum CodingKeys: String, CodingKey {
        case suggestions
        case logRead = "log_read"
    }

    init(_ suggestions: [RuleSuggestion]?) {
        logRead = suggestions != nil
        self.suggestions = (suggestions ?? []).map { suggestion in
            switch suggestion {
            case .allowExactly(let allow):
                Row(
                    kind: "allow_exactly", command: allow.command, folder: allow.folder,
                    rule: "allow exactly \(allow.command)", ownerUnlocked: allow.ownerAllowed, stopped: allow.stopped,
                    wouldStop: nil, apply: RuleSuggestText.applyCommand(allow))
            case .never(let never):
                Row(
                    kind: "never", command: never.command, folder: never.folder, rule: "never \(never.covers)",
                    ownerUnlocked: nil, stopped: nil, wouldStop: never.wouldStop,
                    apply: RuleSuggestText.applyCommand(never))
            }
        }
    }
}
