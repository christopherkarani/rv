import RVDomain

extension HookHost {
    /// Deny process exit: Grok/Claude/Cursor/Antigravity/Muse `0` (JSON is the gate),
    /// Pi/OpenCode/OpenClaw/Hermes `1`, Codex official honor path `2`.
    var denyExitCode: Int32 {
        switch self {
        case .grok, .claude, .cursor, .antigravity, .muse:
            return 0
        case .pi, .opencode, .openclaw, .hermes:
            return 1
        case .codex:
            return 2
        }
    }
}

/// What a codec decoded from host stdin. Closed over shell and file tool.
///
/// Step 8B: the host "spend" attestation ("our native Ask UI already
/// approved") is removed. It was a bare caller-controlled string with no
/// authentication, no human proof, and no continuation binding — it could
/// not satisfy "real human authorization or fail closed". Hosts that still
/// send it decode as ordinary shell requests; the attestation is ignored.
public enum HookRequest: Equatable, Sendable {
    case shell(host: HookHost, command: ShellCommand, cwd: WorkingDirectory?, sessions: HookSessionIDs)
    case file(host: HookHost, file: FileToolAction, cwd: WorkingDirectory?, sessions: HookSessionIDs)

    /// A request whose one session id serves both roles.
    public static func shell(
        host: HookHost, command: ShellCommand, cwd: WorkingDirectory?, session: SessionID?
    ) -> HookRequest {
        .shell(host: host, command: command, cwd: cwd, sessions: HookSessionIDs(attribution: session))
    }

    /// A request whose one session id serves both roles.
    public static func file(
        host: HookHost, file: FileToolAction, cwd: WorkingDirectory?, session: SessionID?
    ) -> HookRequest {
        .file(host: host, file: file, cwd: cwd, sessions: HookSessionIDs(attribution: session))
    }

    public var sessions: HookSessionIDs {
        switch self {
        case .shell(_, _, _, let sessions),
             .file(_, _, _, let sessions):
            return sessions
        }
    }

    /// The host session id: block rows, audit detail. Nil when the host
    /// sent none.
    public var session: SessionID? { sessions.attribution }

    /// What a pending approval is keyed by (`HookSessionIDs.approval`).
    public var approvalSession: SessionID? { sessions.approval }

    /// Whether this agent session can put an ask to a person.
    public var prompt: AgentPrompt { AgentPrompt.of(host: host, permissionMode: sessions.permissionMode) }

    public var host: HookHost {
        switch self {
        case .shell(let host, _, _, _),
             .file(let host, _, _, _):
            return host
        }
    }

    public var cwd: WorkingDirectory? {
        switch self {
        case .shell(_, _, let cwd, _),
             .file(_, _, let cwd, _):
            return cwd
        }
    }

    /// `approvalSession`: a narrower host id (a Codex or Muse turn, a
    /// Hermes task) that may key a pending approval when the host sent no
    /// session id; never an attribution. Defaults to `session`.
    static func decoded(
        host: HookHost,
        command: String?,
        cwd: WorkingDirectory?,
        session: SessionID?,
        approvalSession: SessionID? = nil,
        file: FileToolAction? = nil,
        permissionMode: String? = nil
    ) -> HookDecodeOutcome {
        let sessions = HookSessionIDs(attribution: session, approval: approvalSession, permissionMode: permissionMode)
        if let file {
            return .request(.file(host: host, file: file, cwd: cwd, sessions: sessions))
        }
        guard let command, command.isEmpty == false else {
            return .malformed(.missingCommand)
        }
        return .request(.shell(
            host: host,
            command: ShellCommand(rawValue: command),
            cwd: cwd,
            sessions: sessions
        ))
    }

    /// One request for each file the call names (a patch may name many).
    /// None is malformed: rv cannot tell what the call would change.
    static func files(
        host: HookHost,
        _ files: [FileToolAction],
        cwd: WorkingDirectory?,
        session: SessionID?,
        approvalSession: SessionID? = nil
    ) -> HookDecodeOutcome {
        let sessions = HookSessionIDs(attribution: session, approval: approvalSession)
        let requests = files.map { HookRequest.file(host: host, file: $0, cwd: cwd, sessions: sessions) }
        guard let first = requests.first else { return .malformed(.missingFile) }
        return requests.count == 1 ? .request(first) : .requests(first, Array(requests.dropFirst()))
    }
}

/// The two jobs a host's ids do. `attribution` is the host's session id
/// only: it names the agent session on block and audit rows. `approval`
/// keys a pending approval and its action fingerprint, and falls back to a
/// narrower id (turn, task) when there is no session id, so an ask can
/// still wait for a human; it is `attribution` whenever that is set.
///
/// `permissionMode` is the session's permission mode as the host reported
/// it (Claude Code's `permission_mode`), nil when the host sends none. It
/// only decides how an ask-tier stop reaches a person (`AgentPrompt`),
/// never whether anything is allowed: a forged mode can at most move an
/// ask between the agent's prompt and "run with a way back, else stop".
public struct HookSessionIDs: Equatable, Sendable {
    public var attribution: SessionID?
    public var approval: SessionID?
    public var permissionMode: String?

    public init(attribution: SessionID?, approval: SessionID? = nil, permissionMode: String? = nil) {
        self.attribution = attribution
        self.approval = attribution ?? approval
        self.permissionMode = permissionMode
    }
}

/// Deny presentation: the composed deny content before per-adapter wire
/// rendering. `HookMapper` (the deny-dispatch module) composes it once at
/// this seam; adapters only render. `reason` is the stop text, already
/// composed (`StopNotice.text`: one shape for every stop). `matched`
/// carries the deny's rule match across the seam as data so the Claude
/// adapter can render its rich shape; adapters without a rich shape ignore
/// it. `nextText` is the stop's `who` line, for hosts whose JSON carries a
/// separate `next` (the person's `You` line). `agentText` is the agent-facing text (Claude
/// `permissionDecisionReason`, Cursor `agent_message`) and `personText` the
/// person's card (Claude `systemMessage`, Cursor `user_message`): a rule's
/// stop speaks in two voices (`StopCard`); every other stop says the same
/// text to both unless a caller says otherwise. `reason` is the one text a
/// host that shows a single message uses.
public struct HookDenyPresentation: Equatable, Sendable {
    public var reason: String
    public var rule: RuleID?
    public var matched: RuleMatch?
    public var nextText: String?
    public var agentText: String
    public var personText: String

    public init(
        reason: String,
        rule: RuleID? = nil,
        matched: RuleMatch? = nil,
        nextText: String? = nil,
        agentText: String? = nil,
        personText: String? = nil
    ) {
        self.reason = reason
        self.rule = rule
        self.matched = matched
        self.nextText = nextText
        self.agentText = agentText ?? reason
        self.personText = personText ?? reason
    }
}

public struct HookWire: Equatable, Sendable {
    public var stdout: String
    public var exitCode: Int32
    /// Codex honor path: exit 2 without a stderr blocking reason fail-opens the tool.
    public var stderr: String

    public init(stdout: String, exitCode: Int32, stderr: String = "") {
        self.stdout = stdout
        self.exitCode = exitCode
        self.stderr = stderr
    }
}

/// Host adapter interface: decode host stdin and render allow/deny wire.
/// One deny rendering entry — `encodeDeny(_:)` — takes the presentation
/// `HookMapper` composed; the evaluated/ask/file dispatch that produced
/// it lives in `HookMapper`, not per adapter.
public protocol HostCodec: Sendable {
    var host: HookHost { get }
    func decode(_ stdin: String) -> HookDecodeOutcome
    func proposedAction(from request: HookRequest) -> ProposedAction
    func encodeAllow() -> HookWire
    func encodeDeny(_ presentation: HookDenyPresentation) -> HookWire
    /// Session-start reply carrying rv's house rules (B4). Hosts with no
    /// session-start context wire keep the default, an allow.
    func encodeHouseRules(_ text: String) -> HookWire
    /// The host's own permission prompt, asking the person about the call
    /// (`reason` says why). Nil for hosts with no prompt: the default.
    func encodeNativeAsk(reason: String) -> HookWire?
}

/// One switch for production codecs. Step 8B: every host is deny/allow
/// on the wire; human approval arrives via RVOperatorUI or TTY allow-once
/// plus agent retry, never via host-native spend.
public func productionHostCodec(_ host: HookHost) -> any HostCodec {
    switch host {
    case .pi: PiHostCodec()
    case .opencode: OpenCodeHostCodec()
    case .claude: ClaudeHostCodec()
    case .openclaw: OpenClawHostCodec()
    case .hermes: HermesHostCodec()
    case .grok: GrokHostCodec()
    case .codex: CodexHostCodec()
    case .cursor: CursorHostCodec()
    case .antigravity: AntigravityHostCodec()
    case .muse: MuseHostCodec()
    }
}

extension HostCodec {
    /// Maps a decoded request to a proposed action.
    ///
    /// `.shell` stays an empty-effect shell action. Fingerprint
    /// spelling is `ActionFingerprint.make`. Command text remains supporting
    /// evidence; nil session and cwd occupy empty field slots.
    /// `.file` is a `FileAction` with `resources.path` set; the path never
    /// becomes `ShellCommand` / `supportingCommand`.
    public func proposedAction(from request: HookRequest) -> ProposedAction {
        switch request {
        case .shell(_, let command, let cwd, let sessions):
            return .shell(
                ShellAction.effectOnly(
                    EffectShell(
                        fingerprint: ActionFingerprint.make(
                            host: host,
                            session: sessions.attribution,
                            cwd: cwd,
                            command: command
                        ),
                        scope: ActionScope(workingDirectory: cwd),
                        supportingCommand: command
                    )
                )
            )
        case .file(_, let file, let cwd, let sessions):
            return .file(
                FileAction(
                    fingerprint: ActionFingerprint.make(
                        host: host,
                        session: sessions.attribution,
                        cwd: cwd,
                        file: file
                    ),
                    file: file,
                    scope: ActionScope(workingDirectory: cwd)
                )
            )
        }
    }

    /// Returns empty stdout and exit 0.
    public func encodeAllow() -> HookWire {
        HookWire(stdout: "", exitCode: 0)
    }

    /// No session-start context wire: the event passes like a foreign one.
    public func encodeHouseRules(_ text: String) -> HookWire {
        encodeAllow()
    }

    /// No permission prompt on this host.
    public func encodeNativeAsk(reason: String) -> HookWire? {
        nil
    }

    /// Grok / Pi / OpenCode / OpenClaw / Hermes / Antigravity honor JSON (`decision` key).
    /// Codex / Cursor / Claude must not call this — they own a native honor path.
    public func encodeLeftoverDecisionDeny(_ presentation: HookDenyPresentation) -> HookWire {
        HookWire(
            stdout: hookDenyJSON(
                reason: presentation.reason,
                rule: presentation.rule.map(\.slashDisplay),
                next: presentation.nextText
            ),
            exitCode: host.denyExitCode
        )
    }

    /// `encodeLeftoverDecisionDeny(_:)` from parts.
    public func encodeLeftoverDecisionDeny(
        reason: String,
        rule: RuleID? = nil
    ) -> HookWire {
        encodeLeftoverDecisionDeny(HookDenyPresentation(reason: reason, rule: rule))
    }

    /// Plain presentation from parts: no matched rule, agent stop line.
    /// The spelling plain-sentence callers (malformed payload, daemon
    /// unreachable, timeout) use; rendering still crosses the single
    /// `encodeDeny(_:)` entry.
    public func encodeDeny(
        reason: String,
        rule: RuleID? = nil
    ) -> HookWire {
        encodeDeny(HookDenyPresentation(reason: reason, rule: rule))
    }
}
