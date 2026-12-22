import Foundation
import RVDomain

/// What an unconfirmed `block` of a host becomes (Q4, Chris, 2026-11-27:
/// "Proposal or 1-hour expiry"). Tightening stays free, but a block that
/// would stop agents working must never lock an agent out:
///
/// - the owner, confirmed at a terminal, sets `block` for good;
/// - a block of a host that is not the asking agent's own applies for one
///   hour (`GuardWindow.temporaryBlockLimit`) and then ends on its own, the
///   stored mode untouched underneath;
/// - a block of the asking agent's own host, of a host rv cannot tell apart
///   from it (no agent marker at all), or of a host that is `off` (unwired:
///   blocking it means wiring hooks back in, which an expiry cannot undo
///   exactly) is a proposal: nothing changes until the owner types it;
/// - so does a block of a host an agent's block covered less than
///   `GuardWindow.temporaryBlockCooldown` ago, so an agent re-asking as
///   each hour ends cannot keep another host blocked for good.
///
/// Pure: the shell (`HostModeRun.setMode`) reads the facts and writes the
/// result.
public enum HostTighten {
    /// Why a block waits for the owner.
    public enum ProposalReason: String, Sendable, Equatable {
        /// The host is the one the asking agent runs in.
        case ownHost = "own-host"
        /// No agent marker in the environment: the asker could be any host.
        case unknownCaller = "unknown-caller"
        /// The host is `off`, so blocking it would wire hooks back in.
        case hostOff = "host-off"
        /// An agent's block of this host ended less than
        /// `GuardWindow.temporaryBlockCooldown` ago.
        case cooldown
    }

    public enum Outcome: Sendable, Equatable {
        /// Store `block` in `guard.hosts`, as asked.
        case permanent
        /// Store a block that ends at `window.until`.
        case temporary(GuardWindow)
        /// An agent's block of this host is already open; it is not extended.
        case alreadyTemporary(GuardWindow)
        /// Change nothing; the owner decides.
        case proposal(ProposalReason)
    }

    /// The outcome of a `block` asked for without the owner's check.
    /// `storedMode` is the host's effective stored mode (its entry, else the
    /// global `guard.mode`); `lastBlock` the agent's block stored for this
    /// host, open or ended (`guard.temporary_blocks.<host>` keeps it after
    /// it ends, as the cooldown's start).
    public static func unconfirmedBlock(
        of host: HookHost,
        storedMode: HostMode,
        lastBlock: GuardWindow?,
        callingHosts: Set<HookHost>,
        now: Date
    ) -> Outcome {
        // Already enforcing: storing `block` changes nothing agents feel.
        if storedMode == .block { return .permanent }
        if let lastBlock, lastBlock.isOpen(at: now, limit: GuardWindow.temporaryBlockLimit) {
            return .alreadyTemporary(lastBlock)
        }
        if storedMode == .off { return .proposal(.hostOff) }
        if callingHosts.isEmpty { return .proposal(.unknownCaller) }
        if callingHosts.contains(host) { return .proposal(.ownHost) }
        // A record that is not open (ended, overlong, or with a clock set
        // back before it) starts the cooldown from its `until`.
        if let lastBlock, now < lastBlock.until.addingTimeInterval(GuardWindow.temporaryBlockCooldown) {
            return .proposal(.cooldown)
        }
        return .temporary(GuardWindow(startingAt: now, lasting: GuardWindow.temporaryBlockLimit))
    }
}

/// Which agent hosts this process seems to run under, from the variables
/// each host sets in its tools' environment. A marker only ever adds a
/// host, and more hosts only turn a temporary block into a proposal, so a
/// marker inherited from an outer agent errs toward asking the owner. An
/// agent can unset its markers: then the set is empty and its block is a
/// proposal too (`HostTighten.ProposalReason.unknownCaller`). The one
/// residual case, an agent with no marker of its own under an outer agent
/// that set one, gets at most the one-hour block, which ends on its own.
public enum AgentHostMarkers {
    /// Whether any agent's marker is present: one of rv's hosts, or an
    /// agent rv has no host for (Gemini CLI, Cline, Copilot, Windsurf).
    /// Screens a person drives (`rv term`, bare `rv`) use this; host
    /// decisions use `callingHosts`.
    public static func underAnAgent(in environment: [String: String]) -> Bool {
        callingHosts(in: environment).isEmpty == false
            || environment.keys.contains { key in otherAgents.contains { $0.matches(key) } }
    }

    /// The variable names that made `callingHosts` non-empty, sorted.
    /// Names only: a value can be a key or token and is never shown.
    public static func markerNames(in environment: [String: String]) -> [String] {
        environment.keys.filter { key in
            table.contains { _, markers in markers.contains { $0.matches(key) } }
        }.sorted()
    }

    public static func callingHosts(in environment: [String: String]) -> Set<HookHost> {
        var hosts: Set<HookHost> = []
        for key in environment.keys {
            for (host, markers) in table where markers.contains(where: { $0.matches(key) }) {
                hosts.insert(host)
            }
        }
        return hosts
    }

    private enum Marker {
        case exact(String)
        /// Any name with this start, except a setting a person exports in
        /// their own shell (`settingEndings`: an API key, a model, a path).
        case prefix(String)

        func matches(_ key: String) -> Bool {
            switch self {
            case .exact(let name): key == name
            case .prefix(let start):
                key.hasPrefix(start) && AgentHostMarkers.settingEndings.contains { key.hasSuffix($0) } == false
            }
        }
    }

    /// Endings of variables people set for an agent in their own shell
    /// (`GROK_API_KEY`, `HERMES_MODEL`, `MUSE_HOME`). Such a name is not a
    /// sign an agent is running: with it counted, a person's own terminal
    /// read as an agent's and `rv observe on` / `rv pause` never asked for
    /// Touch ID (18 Dec 2026).
    static let settingEndings = [
        "_KEY", "_TOKEN", "_SECRET", "_PASSWORD", "_URL", "_HOST", "_MODEL", "_PROVIDER",
        "_DIR", "_HOME", "_PATH", "_CONFIG", "_PROFILE", "_REGION", "_DEBUG", "_LOG_LEVEL",
    ]

    // Only what an agent sets for the commands it runs. Settings a person
    // exports in their own shell are not markers: CODEX_HOME,
    // CLAUDE_CODE_USE_BEDROCK and the other CLAUDE_CODE_ settings,
    // OPENCODE_API_KEY / OPENCODE_CONFIG, PI_CODING_AGENT_DIR, and
    // CURSOR_TRACE_ID (Cursor sets it in its terminal for people too).
    private static let table: [(HookHost, [Marker])] = [
        (.claude, [.exact("CLAUDECODE"), .exact("CLAUDE_CODE_ENTRYPOINT")]),
        (.codex, [
            .exact("CODEX_SANDBOX"), .exact("CODEX_SANDBOX_NETWORK_DISABLED"), .exact("CODEX_THREAD_ID"), .exact("CODEX_CI"),
            .exact("CODEX_CLI"),
        ]),
        (.cursor, [.exact("CURSOR_AGENT")]),
        (.opencode, [.exact("OPENCODE")]),
        (.grok, [.prefix("GROK_")]),
        (.pi, [.exact("PI_CODING_AGENT")]),
        (.openclaw, [.prefix("OPENCLAW_")]),
        (.hermes, [.prefix("HERMES_")]),
        (.antigravity, [.prefix("ANTIGRAVITY_")]),
        (.muse, [.prefix("MUSE_")]),
    ]

    /// Agents with no rv host, by the variable each sets in its tools'
    /// environment. Settings a person may export themselves (a model name,
    /// a token) are left out.
    private static let otherAgents: [Marker] = [
        .exact("GEMINI_CLI"),
        .exact("CLINE_TASK_ID"),
        .exact("COPILOT_CLI"), .exact("GITHUB_COPILOT_CLI_MODE"), .exact("COPILOT_AGENT"),
        .exact("WINDSURF_SESSION"),
    ]
}
