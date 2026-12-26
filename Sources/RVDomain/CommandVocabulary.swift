/// rv's one vocabulary table: every top-level command, verdict word and
/// glyph rv shows a person or an agent. Hook unlock text, the decision
/// words and help dispatch read their words from here; tests check that
/// the parser, every help page and the docs name only commands in it. New
/// copy takes its words from here, so a rename is one edit plus an alias.
///
/// It lives in `RVDomain`, not `RVCLI` or `RVPresentation`, because hook
/// deny text (`RVHooks`) depends only on `RVDomain`: this is the lowest
/// module every reader already imports, so no reader needs a new edge. It
/// is plain data with no behavior.
public enum CommandVocabulary {
    /// The program name a person types.
    public static let program = "rv"

    /// Every top-level command `rv` accepts today, plus `help`. The raw
    /// value is the spelling. The parser's subcommand list and this enum
    /// must name the same commands (`CommandVocabularyParityTests`).
    public enum Command: String, CaseIterable, Sendable {
        case run
        case opencode
        /// `rv claude`, `rv codex`, `rv agy`, `rv pi`: the agent in a box (box-first 6.1).
        case claude
        case codex
        case agy
        case pi
        case workspace
        case box
        /// `rv browser`: the screen of the box's own browser; `share` and
        /// `forget` one site's login there.
        case browser
        case test
        case `try`
        case term
        /// `rv status`: the four lines bare `rv` printed before rv term (C4).
        case status
        case wait
        case undo
        /// `rv review on`: Opus 5.5 reviews a box's finished code.
        case review
        case explain
        case check
        case prompt
        case news
        /// `rv week`: the Monday recap you opt into.
        case week
        /// `rv tune`: teach the judge (H5).
        case tune
        case packs
        case protect
        case policy
        /// Plain English in, a tested rule out (F4).
        case rule
        case scan
        case service
        case hook
        case setup
        case initialize = "init"
        case uninstall
        case upgrade
        case doctor
        case allowOnce = "allow-once"
        case allowlist
        case egress
        case safety
        /// Loosen proposals agents filed (F2).
        case proposals
        case blocks
        /// `rv log`: the same ledger as `blocks`, in fixed columns.
        case log
        case host
        /// `rv hooks`: each agent's hook, and stops on, watching or off for
        /// one. The face of `host mode`, `observe` and `pause`.
        case hooks
        /// `rv pause 10m` (H4).
        case pause
        /// `rv observe on|off`: every command runs; would-stops are logged.
        case observe
        /// `rv analytics on|off`: rv's anonymized usage counts (opt-out).
        case analytics
        /// `rv auto on|off`: the on-device judge (Laya) also stops risky commands.
        case auto
        /// `rv usage`: today's spend across agents, and a daily line.
        case usage
        case audit
        /// `rv connect`: link this machine to an rv Console with a code (N1).
        case connect
        /// `rv keep`: keep the key on the clipboard (v6c).
        case keep
        case secrets
        /// `rv keys`: every key at a glance.
        case keys
        case login
        case mcp
        case managed
        case report
        case `operator`
        /// `rv help [<command>]`, answered before the parser runs.
        case help

        /// What a person types: `rv allow-once`.
        public var invocation: String {
            "\(CommandVocabulary.program) \(rawValue)"
        }
    }

    /// Verdict words rv prints today, lowercase. Callers change case
    /// (`DENY`, `BLOCKED`) where their surface needs it.
    public enum Verdict {
        /// The policy verdict that lets a command run.
        public static let allow = "allow"
        /// The policy verdict that stops a command.
        public static let deny = "deny"
        /// The policy verdict that holds a command until a human approves
        /// it. Hooks cannot pause, so a host sees it as a deny with guidance.
        public static let ask = "ask"
        /// rv could not finish evaluating (`Decision.indeterminate`).
        public static let incomplete = "incomplete"
        /// `rv test` result for an allow.
        public static let allowed = "allowed"
        /// `rv test` result for a deny.
        public static let blocked = "blocked"
    }

    /// The verdict on a stop an agent's own screen shows: `✕ rv stopped
    /// this · <why>`. There the person did not type rv, so the card says
    /// who is talking (Chris, 22 Dec 2026). rv's own screens say `Stopped`.
    public static let stopCardVerdict = "rv stopped this"

    /// The six glyphs every rv screen is built from (North Star v2,
    /// "The language", with the v5c rv term cut's event words that Q1
    /// chose: `✓ ran`, `◐ would stop`, `✕ stopped`, `⏺ asks`). Not
    /// printed yet; new screens take them from here.
    public enum Glyph: String, CaseIterable, Sendable {
        /// rv speaking; headers.
        case rv = "◆"
        /// The command really did not run.
        case stopped = "✕"
        /// Watch (observe) mode would have stopped it and let it run.
        case watched = "◐"
        /// It ran; success, healthy.
        case done = "✓"
        /// The one command to type next: a grey `>` (the one look,
        /// 2026-12-20). rv for Mac draws its own arrow.
        case next = ">"
        /// Waiting for a human to approve it.
        case ask = "⏺"

        /// The label printed beside the glyph on a heading or legend.
        public var word: String {
            switch self {
            case .rv: "rv"
            case .stopped: "Stopped"
            case .watched: "Watched"
            case .done: "Done"
            case .next: "Next"
            case .ask: "Asks"
            }
        }

        /// The event word on a log or status line (`◐ would stop`), or
        /// `nil` for glyphs that do not mark an event.
        public var eventWord: String? {
            switch self {
            case .rv, .next: nil
            case .stopped: "stopped"
            case .watched: "would stop"
            case .done: "ran"
            case .ask: "asks"
            }
        }
    }

    /// A new name from Q1 (Chris, 2026-11-27) for something rv already
    /// does. rv reads it as the spelling it `runs` before anything else
    /// sees the arguments, so both spellings print the same bytes and exit
    /// with the same code. The old spelling stays a permanent alias.
    public enum Alias: String, CaseIterable, Sendable {
        case why
        case unlock
        case `guard`
        case watch
        case secretsAdd = "secrets add"
        /// `rv audit forward status` errored before N1; it now shows
        /// `rv connect status`.
        case auditForwardStatus = "audit forward status"
        /// The five-word cut (Chris, 2026-12-10): one keys noun.
        /// `rv keys add [NAME]` keeps the key on the clipboard, as `rv keep`.
        case keysAdd = "keys add"
        /// The five-word cut: one history. `rv log --week` is `rv week`.
        case logWeek = "log --week"
        /// The second cut (Chris, 2026-12-10): words, not flags.
        /// `rv log week` is `rv week` too.
        case logWeekWord = "log week"
        /// Chris (2026-12-11): app and agent sign-ins read as `rv auth`,
        /// like gh. `rv auth <app> login` is `rv login connect <app>`.
        case authLogin = "auth login"
        /// `rv auth <app> logout` is `rv login logout <app>`.
        case authLogout = "auth logout"
        /// `rv auth status [<app>...]` is `rv login check`.
        case authStatus = "auth status"
        /// Bare `rv auth` (and `rv auth list`) is `rv login`.
        case auth
        /// `rv agents` is `rv hooks` (Chris, 2026-12-21).
        case agents

        /// The words a person types after `rv`: `["secrets", "add"]`.
        public var words: [String] {
            rawValue.split(separator: " ").map(String.init)
        }

        /// The spelling it runs. `hostSlot` marks where the first
        /// positional the person typed goes: `rv guard claude` runs
        /// `rv host mode claude block`.
        public var runs: [String] {
            switch self {
            case .why: [Command.explain.rawValue]
            case .unlock: [Command.allowOnce.rawValue]
            case .guard: [Command.host.rawValue, "mode", Self.hostSlot, Self.blockMode]
            case .watch: [Command.host.rawValue, "mode", Self.hostSlot, Self.observeMode]
            case .secretsAdd: [Command.secrets.rawValue, "set"]
            case .auditForwardStatus: [Command.connect.rawValue, "status"]
            case .keysAdd: [Command.keep.rawValue]
            case .logWeek, .logWeekWord: [Command.week.rawValue]
            case .authLogin: [Command.login.rawValue, "connect"]
            case .authLogout: [Command.login.rawValue, "logout"]
            case .authStatus: [Command.login.rawValue, "check"]
            case .auth: [Command.login.rawValue]
            case .agents: [Command.hooks.rawValue]
            }
        }

        /// `rv guard <host>`, as help and docs show it.
        public var spelling: String {
            ([CommandVocabulary.program] + words + (runs.contains(Self.hostSlot) ? [Self.hostSlot] : []))
                .joined(separator: " ")
        }

        /// What a person types, before any arguments: `rv why`,
        /// `rv secrets add`. Messages that name a command to type use it.
        public var invocation: String {
            ([CommandVocabulary.program] + words).joined(separator: " ")
        }

        /// `rv host mode <host> block`.
        public var target: String {
            ([CommandVocabulary.program] + runs).joined(separator: " ")
        }

        public static let hostSlot = "<host>"
        /// `HostMode` lives in RVPolicy, which RVDomain does not import;
        /// `HostModeAliasTests` pins these to its raw values.
        static let blockMode = "block"
        static let observeMode = "observe"

        /// The alias `arguments` starts with, if any (the longest match).
        public static func leading(_ arguments: [String]) -> Alias? {
            allCases
                .filter { arguments.starts(with: $0.words) }
                .max { $0.words.count < $1.words.count }
        }
    }

    /// What `CommandVocabulary.expand` made of the arguments.
    public enum Expansion: Equatable, Sendable {
        /// No alias: run the arguments as they are.
        case unchanged
        /// An alias, rewritten to the spelling it runs.
        case expanded([String])
        /// An alias that needs a positional (`rv guard` names a host) and
        /// was given none.
        case missingArgument(Alias)
    }

    /// `arguments` (the words after `rv`) with a leading alias rewritten to
    /// the spelling it runs. The rest of the arguments keep their order;
    /// the first positional fills `hostSlot`, and a help flag stands in for
    /// a missing one, so `rv guard --help` shows `rv host mode`'s page.
    public static func expand(_ typed: [String]) -> Expansion {
        let arguments = appFirst(typed)
        guard let alias = Alias.leading(arguments) else { return .unchanged }
        let rest = Array(arguments.dropFirst(alias.words.count))
        guard let slot = alias.runs.firstIndex(of: Alias.hostSlot) else {
            return .expanded(alias.runs + rest)
        }
        let prefix = Array(alias.runs[..<slot])
        let suffix = Array(alias.runs[(slot + 1)...])
        guard let host = firstPositional(rest) else {
            let asksForHelp = rest.contains { $0 == "--help" || $0 == "-h" }
            return asksForHelp ? .expanded(prefix + rest) : .missingArgument(alias)
        }
        var filled = rest
        filled.insert(contentsOf: suffix, at: host + 1)
        return .expanded(prefix + filled)
    }

    /// `rv auth codex login` read as `rv auth login codex`: the app first,
    /// then the verb, is the spelling rv shows (Chris, 2026-12-20); the
    /// verb-first order stays a quiet alias. Only a plain app word before
    /// `login`, `logout` or `status` moves; anything else is left as typed.
    ///
    /// `rv codex auth login` and `rv codex login` (the agent's own words)
    /// are the same sign-in: rv would otherwise start a box and pass `auth login` to
    /// the agent inside it. Only the box agents rv signs in, and only
    /// with nothing between the agent and `auth`.
    public static func appFirst(_ arguments: [String]) -> [String] {
        let verbs: Set<String> = ["login", "logout", "status"]
        let agents: Set<String> = [Command.claude.rawValue, Command.codex.rawValue, Command.agy.rawValue]
        if arguments.count >= 3, agents.contains(arguments[0]), arguments[1] == "auth", verbs.contains(arguments[2]) {
            return ["auth", arguments[2], arguments[0]] + arguments.dropFirst(3)
        }
        // `rv codex login`: the agent's own sign-in verb, which rv holds.
        if arguments.count >= 2, agents.contains(arguments[0]), ["login", "logout"].contains(arguments[1]) {
            return ["auth", arguments[1], arguments[0]] + arguments.dropFirst(2)
        }
        guard arguments.count >= 3, arguments[0] == "auth", verbs.contains(arguments[2]),
            arguments[1].hasPrefix("-") == false, verbs.contains(arguments[1]) == false, arguments[1] != "list"
        else { return arguments }
        return [arguments[0], arguments[2], arguments[1]] + arguments.dropFirst(3)
    }

    /// The index of the first word that is not a flag; after `--`, the word
    /// that follows it.
    private static func firstPositional(_ words: [String]) -> Int? {
        for (index, word) in words.enumerated() {
            if word == "--" { return index + 1 < words.count ? index + 1 : nil }
            if word.hasPrefix("-") == false { return index }
        }
        return nil
    }

    /// A name rv will accept later, for a command it has today or one still
    /// to build. Data only: nothing parses these yet. Names rv accepts now
    /// are in `Alias`.
    public struct PlannedName: Equatable, Sendable {
        public enum Status: Equatable, Sendable {
            /// Chris chose it.
            case decided
            /// The build plan's Q1 recommendation, not yet decided.
            case recommended
        }

        /// The new spelling, placeholders in angle brackets.
        public let spelling: String
        /// The spelling that does it today, or `nil` when no one command does.
        public let today: String?
        public let status: Status

        public init(spelling: String, today: String?, status: Status) {
            self.spelling = spelling
            self.today = today
            self.status = status
        }
    }

    /// Planned names from the North Star build plan, "Decisions for Chris" Q1.
    public static let plannedNames: [PlannedName] = [
        // `rv protect <tool>` (Chris, 2026-11-22) shipped in G6: it is
        // `Command.protect` now, not a planned name.
        PlannedName(spelling: "rv rules forget <n>", today: nil, status: .recommended),
    ]

    /// Host mode words from the v5c rv term cut that Q1 chose. Not
    /// printed yet. The event words are on `Glyph.eventWord`.
    public enum PlannedWord {
        /// Host mode `block`, as a state.
        public static let guarding = "guarding"
        /// Host mode `observe`, as a state.
        public static let watching = "watching"
    }
}
