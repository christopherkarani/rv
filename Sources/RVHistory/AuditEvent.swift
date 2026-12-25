import Foundation

/// Open vocabulary so newer writers never break older readers.
/// Dotted names filter by prefix: `egress` matches `egress.denied`.
public enum AuditEventKind: RawRepresentable, Sendable, Hashable, Codable {
    case fixed(Fixed)
    /// `workspace.<phase>`, one per workspace lifecycle phase.
    case workspace(String)
    /// `agent.<phase>`, one per agent instance lifecycle phase.
    case agent(String)
    /// A kind read from a newer writer; the raw string as read.
    case unrecognized(String)

    public enum Fixed: String, Sendable, Hashable, CaseIterable {
        case commandDenied = "command.denied"
        /// An observe-mode would-be deny: enforcement would have blocked, the
        /// door allowed.
        case commandObserved = "command.observed"
        /// A deny the Policy gate overrode (allow-once, allowlist, rebase
        /// recovery, contained delete).
        case commandOverride = "command.override"
        case egressDenied = "egress.denied"
        /// An audit-mode would-be deny (`sandbox.enforcement: audit`): the egress
        /// allowlist would have refused, and the proxy admitted the request past
        /// it, after every other check and before dialing. A later `egress.denied`
        /// for the same host means the request still failed (dial filter, DNS).
        case egressObserved = "egress.observed"
        /// The upload meter (plan piece 4.5) about a site rv hasn't seen: first
        /// bytes counted, asked past the limit, allowed, refused. `detail.bytes`
        /// is the count at that moment; never content.
        case egressUpload = "egress.upload"
        /// The first call a runtime's proxy dialed to an external host, once per
        /// host per proxy. `detail.port` only; never a path, header or body.
        case egressAllowed = "egress.allowed"
        case admission = "admission"
        case runtimeSession = "runtime.session"
        case runtimeStarted = "runtime.started"
        case runtimeEnded = "runtime.ended"
        case secretUse = "secret.use"
        /// A gateway request the secret's own policy refused; alert-worthy.
        case secretMisuse = "secret.misuse"
        case mcpCall = "mcp.call"
        /// Approvals granted, refused, or rejected as forged; trust of mcp.json.
        case mcpApproval = "mcp.approval"
        /// An upstream MCP tool listed with a definition the user did not
        /// trust (changed, new, or unverifiable pins); its calls ask.
        case mcpToolChanged = "mcp.tool.changed"
        /// `rv mcp serve` started while host configs run MCP servers around
        /// the gateway or hold unreviewed ones; counts only.
        case mcpHostsUngoverned = "mcp.hosts.ungoverned"
        /// A new machine or repo policy revision (`ConfigChangeAudit.policy`).
        case policyChanged = "policy.changed"
        /// The organization bundle: a new serial accepted, or a bundle that
        /// stopped verifying, went away, or verified again.
        case policyManaged = "policy.managed"
        /// One gate setting: safety, a host mode, guard mode, packs, the
        /// allowlist, secret definitions, an egress review.
        case configChanged = "config.changed"
        /// An owner-authentication attempt (`OwnerPresence`), passed or not.
        case ownerAction = "owner.action"
        /// One step of a launch or action approval (asked, shown, answered,
        /// spent). `detail` has ids, digests and the outcome.
        case approvalStep = "approval.step"
        /// Rows that should be in the chain and are not: `detail.lost` audit
        /// rows the hook-local evaluator could not write or spool.
        case auditGap = "audit.gap"
    }

    private static let workspacePrefix = "workspace."
    private static let agentPrefix = "agent."

    public init(rawValue: String) {
        if let fixed = Fixed(rawValue: rawValue) {
            self = .fixed(fixed)
        } else if rawValue.hasPrefix(Self.workspacePrefix) {
            self = .workspace(String(rawValue.dropFirst(Self.workspacePrefix.count)))
        } else if rawValue.hasPrefix(Self.agentPrefix) {
            self = .agent(String(rawValue.dropFirst(Self.agentPrefix.count)))
        } else {
            self = .unrecognized(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .fixed(let fixed): fixed.rawValue
        case .workspace(let phase): Self.workspacePrefix + phase
        case .agent(let phase): Self.agentPrefix + phase
        case .unrecognized(let raw): raw
        }
    }

    public static let commandDenied: AuditEventKind = .fixed(.commandDenied)
    public static let commandObserved: AuditEventKind = .fixed(.commandObserved)
    /// `detail["lean"]` on a `command.observed` the lean stop list let run
    /// under guard (`LeanStops`), not watch mode.
    public static let leanDetailKey = "lean"
    public static let commandOverride: AuditEventKind = .fixed(.commandOverride)
    public static let egressDenied: AuditEventKind = .fixed(.egressDenied)
    public static let egressObserved: AuditEventKind = .fixed(.egressObserved)
    public static let egressUpload: AuditEventKind = .fixed(.egressUpload)
    public static let egressAllowed: AuditEventKind = .fixed(.egressAllowed)
    public static let admission: AuditEventKind = .fixed(.admission)
    public static let runtimeSession: AuditEventKind = .fixed(.runtimeSession)
    public static let runtimeStarted: AuditEventKind = .fixed(.runtimeStarted)
    public static let runtimeEnded: AuditEventKind = .fixed(.runtimeEnded)
    public static let secretUse: AuditEventKind = .fixed(.secretUse)
    public static let secretMisuse: AuditEventKind = .fixed(.secretMisuse)
    public static let mcpCall: AuditEventKind = .fixed(.mcpCall)
    public static let mcpApproval: AuditEventKind = .fixed(.mcpApproval)
    public static let mcpToolChanged: AuditEventKind = .fixed(.mcpToolChanged)
    public static let mcpHostsUngoverned: AuditEventKind = .fixed(.mcpHostsUngoverned)
    public static let policyChanged: AuditEventKind = .fixed(.policyChanged)
    public static let policyManaged: AuditEventKind = .fixed(.policyManaged)
    public static let configChanged: AuditEventKind = .fixed(.configChanged)
    public static let ownerAction: AuditEventKind = .fixed(.ownerAction)
    public static let approvalStep: AuditEventKind = .fixed(.approvalStep)
    public static let auditGap: AuditEventKind = .fixed(.auditGap)

    public static func == (lhs: AuditEventKind, rhs: AuditEventKind) -> Bool {
        lhs.rawValue == rhs.rawValue
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(rawValue)
    }

    public func matches(_ filter: String) -> Bool {
        rawValue == filter || rawValue.hasPrefix(filter + ".")
    }

    public init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

extension AuditEventKind: CaseIterable {
    /// Every fixed kind. The `workspace.*` and `agent.*` families are open
    /// (one per lifecycle phase) and not listed.
    public static var allCases: [AuditEventKind] { Fixed.allCases.map(AuditEventKind.fixed) }
}

/// What an audit record says happened. Not `Decision`: every event kind
/// has one, including events that are not verdicts (`info`, `failed`).
public enum AuditDecision: String, Sendable, Hashable, Codable {
    case allowed
    case denied
    case pending
    case failed
    case info
}

/// One normalized record (`rv.audit.v1`). Never carries secret values:
/// writers put names and HMAC fingerprints in `detail`, not plaintext.
public struct AuditEvent: Sendable, Equatable, Codable {
    public static let schemaVersion = "rv.audit.v1"

    public var schema: String
    public var time: Date
    public var kind: AuditEventKind
    public var decision: AuditDecision
    public var subject: String
    public var reason: String?
    public var workspace: String?
    public var runtime: String?
    public var agent: String?
    /// Ledger file the event came from.
    public var source: String
    public var detail: [String: String]
    /// SHA-256 of the previous `audit.jsonl` line; set by `AuditLog.append`.
    public var prev: String?
    /// SHA-256 of this event's own `audit.jsonl` line, when read from it.
    /// Never written to the ledger (appends carry none); forwarded in `rv`
    /// format so a recipient can check each event against the next `prev`.
    public var chainHead: String? = nil

    private enum CodingKeys: String, CodingKey {
        case schema, time, kind, decision, subject, reason, workspace, runtime, agent, source, detail, prev, chainHead
    }

    public init(
        time: Date,
        kind: AuditEventKind,
        decision: AuditDecision,
        subject: String,
        reason: String? = nil,
        workspace: String? = nil,
        runtime: String? = nil,
        agent: String? = nil,
        source: String,
        detail: [String: String] = [:]
    ) {
        self.schema = Self.schemaVersion
        self.time = time
        self.kind = kind
        self.decision = decision
        self.subject = subject
        self.reason = reason
        self.workspace = workspace
        self.runtime = runtime
        self.agent = agent
        self.source = source
        self.detail = detail
    }

    /// The agent run this event belongs to: the runtime of a contained
    /// launch, else the hook session of a host agent. Derived, never
    /// encoded, so an event's OCSF uid and its ledger line are unchanged.
    public var agentRun: String? {
        runtime ?? detail["session"]
    }

    /// The Agent Instance rv minted for the run, when the ledger recorded
    /// one (`agentInstance` on admissions, `instance` on instance lines).
    public var agentInstance: String? {
        detail["agentInstance"] ?? detail["instance"]
    }
}

public struct AuditFilter: Sendable, Equatable {
    public var since: Date?
    public var kinds: [String]
    public var limit: Int?

    public init(since: Date? = nil, kinds: [String] = [], limit: Int? = nil) {
        self.since = since
        self.kinds = kinds
        self.limit = limit
    }

    func admits(_ event: AuditEvent) -> Bool {
        if let since, event.time < since { return false }
        if kinds.isEmpty { return true }
        return kinds.contains { event.kind.matches($0) }
    }
}

extension AuditEvent {
    /// A `command.observed` the lean stop list let run under guard
    /// (`detail["lean"]`), not a watch-mode near miss. The person's views
    /// (rv term, the week) leave it out.
    public var isLeanCut: Bool {
        kind == .commandObserved && detail[AuditEventKind.leanDetailKey] == "true"
    }
}
