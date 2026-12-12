/// Which of rv's two human tiers an unlockable deny is in
/// (`HookAuthorization.ask`). ROUTING ONLY: a tier never allows anything
/// by itself; the hook door decides how an `ask` reaches a person.
///
/// - `stop`: the deny stops on every agent, with a one-line unlock
///   (`rv allow-once`), as every ask did in rv 0.3.0.
/// - `ask`: risky but often right. Where the agent has a prompt (Claude
///   Code) the agent's own prompt asks. Where it has none (Codex, Cursor
///   and the rest, Claude Code in bypass mode) it runs only after rv kept a
///   way back (a copy, or the commit a deleted branch pointed at), and is
///   logged as "would ask"; with no way back it stops.
///
/// Unreadable commands, secrets, discards, force pushes and everything
/// pinned are never `ask`.
public enum AskTier: Sendable, Equatable {
    case stop
    case ask

    /// The day-one packs plus secrets: their unlockable denies are stops.
    /// A deny from a pack the person turned on is an ask.
    static let stopPacks: Set<PackID> = Set(dayOnePackIDs + [.coreSecrets, .coreJudge, .coreMCP])

    /// Ask-tier rules of the day-one packs.
    static let askRules: Set<RuleID> = [
        RuleID(pack: .coreGit, pattern: "branch-force-delete"),
        RuleID(pack: .coreFilesystem, pattern: "mv-dynamic-path"),
        RuleID(pack: .coreFilesystem, pattern: "redirect-truncate-dynamic-path"),
    ]

    public static func of(_ result: EvaluationResult) -> AskTier {
        guard case .deny(let deny) = result.decision else { return .stop }
        if result.analysis.innermost == .unwrapLimited { return .stop }
        if askRules.contains(deny.ruleID) { return .ask }
        switch BuiltinRule(deny.ruleID) {
        case .nestedAgentBypass?:
            return .ask
        case .remoteBranchMutation?:
            // Deleting a branch that is not shared (shared ones are a pinned
            // stop). A push rv could not parse, or a force push, stops.
            if case .deleteRemoteRef? = result.analysis.gitAction { return .ask }
            return .stop
        case .some:
            return .stop
        case nil:
            break
        }
        return stopPacks.contains(deny.ruleID.pack) ? .stop : .ask
    }
}

/// Whether the agent asking can put a question to a person.
public enum AgentPrompt: Sendable, Equatable {
    /// The agent shows its own permission prompt (Claude Code in default,
    /// plan, acceptEdits or auto mode; Pi with a screen, through rv's package).
    case native
    /// The agent refuses anything it would ask about (Claude Code
    /// `dontAsk`): an ask is still sent, and the agent turns it into a
    /// refusal, as the person told it to.
    case refuses
    /// Nobody can be asked (Codex and the other hosts, Claude Code in
    /// `bypassPermissions`). Cursor is here too: its hook `ask` is not
    /// reliably shown to a person (auto-run, background agents,
    /// `cursor-agent --force`), and rv's Cursor adapter turns it into a
    /// deny, so a prompt there would be a stop without its unlock code.
    case none

    /// The `prompt` rv's Pi package sends when its Pi has a screen to ask
    /// on (`ctx.hasUI` and `ctx.ui.select`): TUI and RPC modes. Print and
    /// JSON modes send none, so nobody can be asked there.
    public static let piPromptUI = "ui"

    /// The `prompt` rv's OpenCode 2 plugin sends when it can put rv's ask
    /// to a person in OpenCode's own permission prompt (Allow once /
    /// Reject; Esc and five minutes without an answer reject). OpenCode 1
    /// and a plugin with no prompt send none, so nobody can be asked there.
    public static let opencodePromptUI = "ui"

    /// The prompt `host` offers, from the permission mode it reported.
    /// Pi reports through rv's own package: `piPromptUI` means the package
    /// shows rv's ask inline (Allow once / Stop). OpenCode likewise, through
    /// rv's plugin (`opencodePromptUI`).
    public static func of(host: HookHost, permissionMode: String?) -> AgentPrompt {
        switch host {
        case .claude:
            switch permissionMode {
            case "bypassPermissions": return .none
            case "dontAsk": return .refuses
            default: return .native
            }
        case .pi:
            return permissionMode == piPromptUI ? .native : .none
        case .opencode:
            return permissionMode == opencodePromptUI ? .native : .none
        case .cursor, .grok, .openclaw, .hermes, .codex, .antigravity, .muse:
            return .none
        }
    }
}

/// The prompt of the agent whose hook call is being decided, bound by the
/// hook door for the call (`hookWire`). Nil on every other door (`rv check`,
/// MCP, the terminal): only a hook call routes an ask-tier stop.
public enum AgentPromptContext {
    @TaskLocal public static var current: AgentPrompt?
}
