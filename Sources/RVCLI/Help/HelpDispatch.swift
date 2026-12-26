#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import ArgumentParser
import Foundation
import RVDomain
import RVPresentation
import RVTheme
import RVTUI

/// Help surfaces reachable via `rv`, `rv help …`, or `<cmd> --help`.
public enum HelpTopic: Equatable, Sendable, CaseIterable {
    case root
    /// `rv help all`: every command, the hidden ones too.
    case all
    case help
    case test
    case `try`
    case term
    case status
    case wait
    case undo
    case browser
    case review
    case explain
    case check
    case prompt
    case news
    case week
    case tune
    case service
    case serviceStatus
    case serviceRestart
    case hook
    case setup
    case initialize
    case uninstall
    case upgrade
    case doctor
    case allowOnce
    case packs
    case protect
    case scan
    case policy
    case rule
    case allowlist
    case safety
    case proposals
    case blocks
    case log
    case host
    case hooks
    case pause
    case observe
    case analytics
    case auto
    case usage
    case audit
    case connect
    case keep
    case secrets
    case keys
    case mcp
    case managed
    case report
    case run
    case opencode
    /// `rv claude`, `rv codex`, `rv agy`, `rv pi`.
    case agents
    case workspace
    case box
    case `operator`
    case egress
    case login
}

/// Intercepts help argv before ArgumentParser so passthrough commands still
/// get help, and every command gets rv's page rather than ArgumentParser's.
///
/// Whether a `--help` is rv's is read from the parser's own grammar
/// (`CommandGrammar`), so a new flag or positional needs no edit here.
public enum HelpDispatch {
    /// When non-`nil`, the process should print that page and exit 0.
    public static func topic(arguments: [String]) -> HelpTopic? {
        if arguments.isEmpty { return .root }

        let help = CommandVocabulary.Command.help.rawValue
        if arguments[0] == help {
            let path = arguments.dropFirst().filter { isHelpFlag($0) == false }
            if path.isEmpty { return .root }
            if path == [help] { return .help }
            if path == [allWord] { return .all }
            // A passthrough command (`rv help box list`) keeps its own page.
            return (0...path.count).reversed().lazy.compactMap { page(before: path.prefix($0)) }.first ?? .root
        }

        guard let index = arguments.firstIndex(where: isHelpFlag) else { return nil }
        return page(before: arguments[..<index])
    }

    public static func text(_ topic: HelpTopic, palette: Palette, all: Bool = false, standing: HelpStanding? = nil) -> String {
        let full = HelpCatalog.page(topic)
        var page = all ? full : (HelpShort.page(topic, full: full) ?? full)
        if topic == .root { page.standing = standing }
        return PrettyWriter.join(HelpRenderer().render(page, palette: palette))
    }

    /// `--all` after the help flag (`rv keys --help --all`, `rv help keys
    /// --all`): the full page, notes and all. A command's own `--all`
    /// before the help flag (`rv log --all --help`) is not it.
    static func wantsAll(_ arguments: [String]) -> Bool {
        if arguments.first == CommandVocabulary.Command.help.rawValue { return arguments.dropFirst().contains(allFlag) }
        guard let index = arguments.firstIndex(where: isHelpFlag) else { return false }
        return arguments[(index + 1)...].contains(allFlag)
    }

    static let allFlag = "--all"

    /// The refusal for `rv help WORD` when WORD is no command (`rv help
    /// nosuch`), worded as `rv nosuch` is. Nil for a real page, `all`,
    /// `help`, a flag, or a question in quotes (`rv help "undo a delete"`).
    public static func unknownTopic(arguments: [String], environment: [String: String], stderrIsTTY: Bool) -> String? {
        guard arguments.count >= 2, arguments[0] == CommandVocabulary.Command.help.rawValue else { return nil }
        let word = arguments[1]
        guard word != allWord, word != CommandVocabulary.Command.help.rawValue, word.hasPrefix("-") == false,
              word.contains(where: \.isWhitespace) == false
        else { return nil }
        return UnknownCommand.message(arguments: [word], environment: environment, stderrIsTTY: stderrIsTTY)
    }

    /// Renders help for the live TTY/color probe. Returns `true` when handled.
    public static func tryEmit(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        stdoutIsTTY: Bool? = nil
    ) -> Bool {
        let search = HelpSearch.query(arguments: arguments)
        guard let topic = topic(arguments: arguments) else { return false }
        let ttyOut = stdoutIsTTY ?? CLIProcess.stdoutIsTTY()
        let probe = ThemeProbeFactory.make(
            jsonFlag: false,
            robotFlag: false,
            plainFlag: false,
            noColorFlag: false,
            stdinIsTTY: false,
            stdoutIsTTY: ttyOut,
            environment: CLIProcess.context?.environment ?? environment
        )
        let ctx = CommandContext(
            command: "help",
            probe: probe,
            requested: .automatic,
            explicitRobot: false
        )
        let palette: Palette
        switch ctx.appearance {
        case .robot:
            palette = colorOffPalette
        case .pretty(let painted):
            palette = painted
        }
        if let search {
            CommandContext.writeStdout(HelpSearch.text(search, palette: palette))
            return true
        }
        let standing = topic == .root ? HelpStandingProbe.live(environment: CLIProcess.context?.environment ?? environment) : nil
        CommandContext.writeStdout(text(topic, palette: palette, all: wantsAll(arguments), standing: standing))
        return true
    }

    /// The page a help flag after `tokens` asks for, walking the parser's
    /// grammar: subcommand names descend, and a command's own options and
    /// flags (with their values) are skipped. `nil` when the help flag is
    /// not rv's: it follows `--`, an option still waiting for its value, or
    /// input a passthrough argument captures (a positional or an unknown
    /// option on a command like `rv run`). Anywhere else an unknown option
    /// or an extra positional still gets the page: ArgumentParser would
    /// answer it with its own help. Without a grammar (`CommandGrammar.rv`
    /// is `nil`) it is always `nil`: ArgumentParser answers on its own.
    static func page(
        before tokens: ArraySlice<String>, grammar: CommandGrammar? = CommandGrammar.rv
    ) -> HelpTopic? {
        guard var node = grammar?.command else { return nil }
        var command: ParsableCommand.Type = RV.self
        var page = HelpTopic.root
        var rest = tokens
        while let token = rest.popFirst() {
            if token == "--" { return nil }
            if let child = node.subcommand(named: token),
               let childCommand = command.configuration.subcommands.first(where: { $0._commandName == child.commandName })
            {
                node = child
                command = childCommand
                page = HelpTopic.owning(command) ?? page
                continue
            }
            if token.hasPrefix("-"), let argument = node.argument(spelled: token) {
                if argument.kind == .option, token.contains("=") == false, rest.popFirst() == nil {
                    return nil
                }
                continue
            }
            if node.capturesPassthrough { return nil }
        }
        return page
    }

    /// `rv help all`.
    static let allWord = "all"

    private static func isHelpFlag(_ token: String) -> Bool {
        token == "-h" || token == "--help"
    }
}

extension HelpTopic {
    /// The commands whose `--help` and `rv help …` show this page. A
    /// command not listed shows its nearest listed parent's page.
    var commands: [ParsableCommand.Type] {
        switch self {
        case .root: [RV.self]
        case .all: []
        case .help: []
        case .test: [Test.self]
        case .`try`: [Try.self]
        case .term: [Term.self]
        case .status: [StatusSummary.self]
        case .wait: [Wait.self]
        case .undo: [Undo.self]
        case .browser: [BrowserCommand.self]
        case .review: [ReviewCommand.self]
        case .explain: [Explain.self]
        case .check: [CheckCommand.self]
        case .prompt: [PromptCommand.self]
        case .news: [NewsCommand.self]
        case .week: [WeekCommand.self]
        case .tune: [TuneCommand.self]
        case .service: [Service.self]
        case .serviceStatus: [Status.self]
        case .serviceRestart: [Restart.self, Start.self]
        case .hook: [Hook.self]
        case .setup: [Setup.self]
        case .initialize: [Init.self]
        case .uninstall: [Uninstall.self]
        case .upgrade: [Upgrade.self]
        case .doctor: [Doctor.self]
        case .allowOnce: [AllowOnceCommand.self]
        case .packs: [Packs.self]
        case .protect: [Protect.self]
        case .scan: [Scan.self]
        case .policy: [Policy.self]
        case .rule: [RuleCommand.self]
        case .allowlist: [AllowlistCommand.self]
        case .safety: [Safety.self]
        case .proposals: [ProposalsCommand.self]
        case .blocks: [Blocks.self]
        case .log: [Log.self]
        case .host: [HostCommand.self]
        case .hooks: [HooksCommand.self]
        case .pause: [PauseCommand.self]
        case .observe: [ObserveCommand.self]
        case .analytics: [AnalyticsCommand.self]
        case .auto: [AutoCommand.self]
        case .usage: [BudgetCommand.self]
        case .audit: [Audit.self]
        case .connect: [Connect.self]
        case .keep: [Keep.self]
        case .secrets: [Secrets.self]
        case .keys: [Keys.self]
        case .mcp: [MCP.self]
        case .managed: [Managed.self]
        case .report: [ReportCommand.self]
        case .run: [Run.self]
        case .opencode: [OpenCode.self]
        case .agents: [ClaudeCommand.self, CodexCommand.self, AgyCommand.self, PiCommand.self]
        case .workspace: [Workspace.self]
        case .box: [BoxCommand.self]
        case .`operator`: [Operator.self]
        case .egress: [Egress.self]
        case .login: [Login.self]
        }
    }

    /// The page `command` owns, if it has one of its own.
    static func owning(_ command: ParsableCommand.Type) -> HelpTopic? {
        allCases.first { $0.commands.contains { $0 == command } }
    }
}
