import Foundation
import RVHistory

public enum MCPGatewayInput: Sendable, Equatable {
    case client(JSONValue)
    /// A line from the client that is not JSON.
    case clientUnparseable
    case upstream(server: String, message: JSONValue)
    case upstreamExited(server: String)
    /// The runtime started this server again after `restartUpstream` for
    /// this `launch`.
    case upstreamRelaunched(server: String, launch: Int)
    /// Every earlier launch of this server has ended (reaped, a placeholder
    /// server's lease revoked): the runtime now plans and starts `launch`,
    /// and its `startTimeoutSeconds` counts from here.
    case upstreamReaped(server: String, launch: Int)
    /// The runtime did not send this request to `server` (a remote with its
    /// most requests in flight): what waited on it ends now.
    case upstreamUnsent(server: String, id: JSONValue)
    /// Time passed: deadlines are checked, as they are on every input. The
    /// runtime sends one about every second.
    case tick
    /// Serving ends: what is still in flight gets its last record.
    case gatewayStopping
}

public enum MCPGatewayOutput: Sendable, Equatable {
    case toClient(JSONValue)
    case toUpstream(server: String, message: JSONValue)
    case audit(MCPCallRecord)
    /// Any other audit event (for example a rejected forged grant).
    case event(AuditEvent)
    case log(String)
    /// A line for the person, not the agent: the gateway's stderr, and the
    /// terminal it runs in when it has one. Never sent to the client.
    case notice(String)
    /// Stop this upstream now: kill its process, or close its connection.
    /// The core already counts it failed; its exit may still be reported.
    case stopUpstream(server: String)
    /// Start this server again, as it was started at serve start. `launch`
    /// numbers this try; the core waits for no other (`awaitsRelaunch`).
    case restartUpstream(server: String, launch: Int)
}

/// How long the gateway waits for each `tools/list` page. An `initialize`
/// waits its server's `startTimeoutSeconds`, a `tools/call` its
/// `callTimeoutSeconds`.
public struct MCPGatewayDeadlines: Sendable, Equatable {
    public static let standardList: TimeInterval = 30

    public var list: TimeInterval

    public init(list: TimeInterval = standardList) {
        self.list = list
    }
}

/// How an `ask` call got its approval.
public enum MCPApprovalChannel: String, Sendable, Equatable {
    /// The MCP client showed the user an `elicitation/create` prompt.
    case elicitation
    /// `rv mcp approve` with the user present.
    case local
}

/// One `tools/call` decision, for the `mcp.call` audit event. Argument keys only.
public struct MCPCallRecord: Sendable, Equatable {
    /// An approval that let an `ask` call go to the upstream.
    public struct Grant: Sendable, Equatable {
        public var approvalID: String
        public var channel: MCPApprovalChannel

        public init(approvalID: String, channel: MCPApprovalChannel) {
            self.approvalID = approvalID
            self.channel = channel
        }
    }

    /// How the call ended. A refused call cannot carry a duration, and no
    /// outcome is inferred from a missing one.
    public enum Outcome: Sendable, Equatable {
        /// The upstream answered, with a result or an error.
        case ran(durationMilliseconds: Int, grant: Grant?)
        /// Allowed (or granted), then the upstream or rv failed before an answer.
        case interrupted(grant: Grant?)
        /// Allowed (or granted) and about to go upstream. Written before the
        /// call is forwarded; a call whose record cannot be written is refused.
        case forwarding(grant: Grant?)
        /// Stopped for an approval nobody has answered yet.
        case awaiting(approvalID: String?)
        /// The prompt ended and its call was not run: the user refused, the
        /// prompt failed or timed out, its upstream exited while it was
        /// shown, or the user said yes but rv could not run it (its server
        /// was not ready, or no longer listed the tool, or the tool changed).
        case declined(approvalID: String)
        /// Nothing went upstream: rv refused before any grant, or answered itself (search).
        case notRun
    }

    public var server: String
    public var tool: String
    public var decision: MCPToolDecision
    public var argumentKeys: [String]
    public var isError: Bool
    public var reason: String?
    public var outcome: Outcome

    public init(
        server: String, tool: String, decision: MCPToolDecision, argumentKeys: [String], isError: Bool,
        reason: String? = nil, outcome: Outcome
    ) {
        self.server = server
        self.tool = tool
        self.decision = decision
        self.argumentKeys = argumentKeys
        self.isError = isError
        self.reason = reason
        self.outcome = outcome
    }

    public var approvalID: String? {
        switch outcome {
        case .ran(_, let grant), .interrupted(let grant), .forwarding(let grant): grant?.approvalID
        case .awaiting(let id): id
        case .declined(let id): id
        case .notRun: nil
        }
    }

    public var approvedVia: MCPApprovalChannel? {
        switch outcome {
        case .ran(_, let grant), .interrupted(let grant), .forwarding(let grant): grant?.channel
        case .awaiting, .declined, .notRun: nil
        }
    }

    public var durationMilliseconds: Int? {
        if case .ran(let duration, _) = outcome { duration } else { nil }
    }

    /// The approval prompt for an `ask` call ended without a yes.
    public var declined: Bool {
        if case .declined = outcome { true } else { false }
    }
}

/// The MCP gateway as a state machine: messages in, messages and audit out.
/// No I/O, so every protocol rule is unit-testable. `MCPGatewayRuntime`
/// supplies processes and pipes.
public struct MCPGatewayCore {
    public static let supportedVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    public static let upstreamVersion = "2025-06-18"
    public static let separator = "__"

    public struct Upstream: Sendable {
        public var definition: MCPServerDefinition
        /// Secret name → value given to this upstream; scrubbed from everything it returns.
        public var secretValues: [(name: String, value: String)]

        public init(definition: MCPServerDefinition, secretValues: [(name: String, value: String)] = []) {
            self.definition = definition
            self.secretValues = secretValues
        }
    }

    enum UpstreamPhase: Equatable {
        case starting
        case ready
        case failed(String)
        /// It was ready this session, then went away for `reason`; it is
        /// being brought back. Settled: a call gets an error at once.
        case restarting(String, RestartStage)
    }

    enum RestartStage: Equatable {
        /// rv stopped it; its exit has not been seen yet.
        case stopping
        /// Its exit was seen; it is started again at this time.
        case waiting(until: Date)
        /// `restartUpstream` was sent for this launch: rv waits for its last
        /// process to be reaped (no deadline here: the runtime bounds that
        /// wait and reports an exit past it), then plans and starts it.
        /// Past `until` (its `startTimeoutSeconds` after the reap) it counts
        /// as gone again, and a late start of this launch is not taken.
        case launching(Int, until: Date?)
        /// The runtime started it: it is initialized (by the same `until`),
        /// then listed again, all of the listing within its own `until`
        /// (`relistPages` list pages' time, set once the listing starts).
        case relisting(until: Date?)
    }

    struct Approval {
        var id: String
        var channel: MCPApprovalChannel
        var grant: MCPCallRecord.Grant { MCPCallRecord.Grant(approvalID: id, channel: channel) }
    }

    /// A `tools/call` the upstream has not answered.
    struct Call {
        var client: JSONValue
        var server: String
        var tool: String
        var keys: [String]
        var approval: Approval?
        var started: Date
        /// Past this the client is told the call timed out. Valid progress
        /// for the call moves it, never past `ceiling`.
        var deadline: Date
        /// The total limit: `callTimeoutCeilingFactor` times the server's
        /// call timeout after `started`, however much progress arrives.
        var ceiling: Date
    }

    /// Every request rv sends upstream, until it is answered or expires.
    enum Pending {
        case initialize(server: String, deadline: Date)
        case list(fanout: Int, server: String, deadline: Date)
        case call(Call)
        /// Cancelled by the client, or timed out: a late answer is dropped.
        /// Forgotten at `until`, or when its server exits.
        case cancelled(server: String, until: Date)
        /// rv's own `ping`, sent after a call to this server timed out. Its
        /// answer is taken here, never forwarded.
        case ping(server: String, deadline: Date)

        /// The upstream that owns this request; nil once cancelled. A reply
        /// from any other upstream must not consume the entry.
        var owner: String? {
            switch self {
            case .initialize(let server, _), .list(_, let server, _), .ping(let server, _): server
            case .call(let call): call.server
            case .cancelled: nil
            }
        }

        var deadline: Date {
            switch self {
            case .initialize(_, let deadline), .list(_, _, let deadline), .ping(_, let deadline): deadline
            case .call(let call): call.deadline
            case .cancelled(_, let until): until
            }
        }
    }

    struct ListFanout {
        var client: JSONValue
        var remaining: Set<String>
        var tools: [JSONValue]
        /// Set when the listing answers `rv_search_tools` instead of `tools/list`.
        var search: Search?
        /// `server\0cursor` pairs already followed; a repeat ends that server's pages.
        var seenCursors: Set<String> = []
        /// Pages fetched per server; capped so a cycling upstream cannot page forever.
        var pages: [String: Int] = [:]
        /// Each server's listed tools, held until its listing ends so they
        /// are checked against its pins as one listing.
        var listed: [String: [JSONValue]] = [:]
        /// The server rv lists again itself after a relaunch, before any call
        /// reaches it; nobody gets this listing.
        var relaunch: String?
        /// Servers whose listing ended without a result.
        var failed: Set<String> = []
    }

    /// Pagination bounds for one `tools/list` fanout.
    static let maximumListPagesPerServer = 64
    static let maximumListedTools = 4096

    struct Search {
        var terms: [String]
        var limit: Int
    }

    static let searchToolName = "rv_search_tools"
    static let callToolName = "rv_call_tool"
    static let searchLimits = (default: 10, maximum: 50)

    /// An `ask` call waiting for the user's answer to an elicitation. The
    /// exact params are kept, so the answer applies to these arguments only.
    struct HeldCall {
        var client: JSONValue
        var server: String
        var tool: String
        var params: JSONObject
        var arguments: JSONValue
        var keys: [String]
        /// The definition the prompt was shown for. Accept runs only while
        /// the tool is still listed with it.
        var binding: MCPToolBinding
        /// The elicitation text the person was shown. Accept runs only when
        /// this text contains the full arguments.
        var shown: String
        var heldAt: Date
    }

    static let argumentPreviewLimit = 600
    /// Unanswered elicitations past this fall back to `rv mcp approve`.
    static let maximumHeld = 64
    /// Longest arguments text an elicitation prompt may carry. Past this a
    /// client UI cannot be trusted to show every byte the user would be
    /// approving, so the call is refused instead of prompted.
    static let maximumElicitationArguments = 4096
    /// An unanswered prompt older than this fails closed on the next message.
    static let heldLifetime: TimeInterval = 300
    /// `mcp.tool.changed` events per server per session; past this one
    /// event says the rest are suppressed. Those tools still ask and are
    /// still queued for `rv mcp trust`, within the queue's budget.
    static let maximumChangeEvents = 64
    /// Tools per server whose definitions a session tracks against the
    /// pins, across all of its listings. A tool past this is never pinned:
    /// it asks, or, once its server listed a hiding tool past this
    /// (`hidingUntracked`), is hidden and refused. One listing already
    /// lists at most this many.
    static let maximumTrackedTools = maximumListedTools
    /// Definitions per server a session offers to the review queue. Past
    /// this a new definition is not queued (its tool still asks).
    static let maximumTrackedChanges = 1024
    /// Longest progress `message` passed to the client, in UTF-8 bytes.
    static let maximumProgressMessageBytes = 512
    /// Longest spelling of a forwarded progress `progress` or `total`.
    static let maximumProgressNumberBytes = 32
    /// Most bytes of an upstream's `initialize` error text that reach stderr.
    static let maximumInitializeErrorBytes = 512

    /// Upstream tool names rv lists and routes. Any other name (prose,
    /// controls, separators, over 64 bytes) is neither listed nor called.
    static func servesToolName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard (1...64).contains(bytes.count) else { return false }
        return bytes.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: "-"):
                true
            default:
                false
            }
        }
    }

    let configuration: MCPConfiguration
    var upstreams: [String: Upstream]
    let order: [String]
    let approvals: MCPApprovalGate
    let pinning: MCPToolPinning
    /// Writes the `mcp.call` record for a call about to go upstream; false
    /// when it could not be written, and the call is then refused.
    let recordForward: @Sendable (MCPCallRecord) -> Bool
    /// Wall time; stamps audit events.
    let clock: () -> Date
    /// Deadlines, held prompts and call durations: a monotonic timeline on
    /// which only differences mean anything.
    let deadlineClock: () -> Date
    let deadlines: MCPGatewayDeadlines
    let version: String

    /// server → tool → definition hash the user trusted; nil when the pin
    /// store could not be read or verified. The gateway never adds pins.
    let pins: [String: [String: String]]?
    /// server → tool → hash of the definition this session last listed. At
    /// most `maximumTrackedTools` tools per server; a tool past that is
    /// never observed, so it is unverified and asks, or is refused once its
    /// server is in `hidingUntracked`.
    var observed: [String: [String: String]] = [:]
    /// `server\0tool` listed this session with a definition that differs
    /// from its pin or from another listing. Sticky: such a tool is never
    /// pinned again this session, whatever it lists next. Only observed
    /// tools are tainted, so this is bounded with `observed`.
    var tainted: Set<String> = []
    /// server → `tool\0hash` offered to the review queue and not dropped by
    /// it; at most `maximumTrackedChanges` per server.
    var reportedChanges: [String: Set<String>] = [:]
    /// server → `tool\0hash` already audited as not pinned; bounded by
    /// `maximumChangeEvents` per server.
    var eventedChanges: [String: Set<String>] = [:]
    /// Servers already told on stderr that the review queue did not keep
    /// some of their tools.
    var queueNoticed: Set<String> = []
    /// Servers already told on stderr that they list more tools than rv tracks.
    var untrackedNoticed: Set<String> = []
    /// Servers already told (stderr and one event) that they reached
    /// `maximumTrackedChanges`, so later changed definitions are not queued.
    var trackingFullNoticed: Set<String> = []
    /// Servers already reported on stderr as having untrusted tools.
    var untrustedNoticed: Set<String> = []
    /// Servers already reported on stderr as listing names rv does not serve.
    var unservedNoticed: Set<String> = []
    /// server → tools a listing this session named with a schema
    /// `schemaNamesHideText` rejects, until a later listing shows them with
    /// one it does not; neither listed nor called. With pinning enforced,
    /// only tools in `observed`, so bounded with it.
    var hidingSchemas: [String: Set<String>] = [:]
    /// Servers that listed such a tool past `maximumTrackedTools`: every
    /// tool of theirs not in `observed` is refused like one in `hidingSchemas`.
    var hidingUntracked: Set<String> = []
    /// Servers already reported on stderr as listing such tools.
    var hidingSchemaNoticed: Set<String> = []
    /// server → `mcp.tool.changed` events written this session.
    var changeEvents: [String: Int] = [:]
    /// pending call id → the `progressToken` the client sent with it.
    var progressTokens: [Int: JSONValue] = [:]
    var phases: [String: UpstreamPhase] = [:]
    /// Servers that answered `initialize` this session: only these restart.
    var everReady: Set<String> = []
    /// server → when it was relaunched, within the last `restartWindow`.
    var relaunches: [String: [Date]] = [:]
    /// server → the tool names its current launch listed, for a server rv
    /// started again this session. A call to any other tool of it is
    /// refused: what an earlier launch listed says nothing about this one.
    /// At most `maximumListedTools` names; a name past that is refused.
    var launchListed: [String: Set<String>] = [:]
    /// A `tools/list` answer gave the client at least one tool, so a server
    /// going or coming back changes what it was told.
    var clientToldTools = false
    var pending: [Int: Pending] = [:]
    var fanouts: [Int: ListFanout] = [:]
    var waiting: [JSONValue] = []
    var held: [String: HeldCall] = [:]
    var clientElicits = false
    var nextID = 1

    public init(
        configuration: MCPConfiguration,
        upstreams: [Upstream],
        approvals: MCPApprovalGate,
        pinning: MCPToolPinning,
        recordForward: @escaping @Sendable (MCPCallRecord) -> Bool,
        version: String = "1",
        clock: @escaping () -> Date = { Date() },
        deadlineClock: @escaping () -> Date = MCPGatewayCore.uptime,
        deadlines: MCPGatewayDeadlines = MCPGatewayDeadlines()
    ) {
        self.configuration = configuration
        self.upstreams = Dictionary(upstreams.map { ($0.definition.name, $0) }, uniquingKeysWith: { first, _ in first })
        self.order = upstreams.map(\.definition.name)
        self.approvals = approvals
        self.pinning = pinning
        self.pins = pinning.pins
        self.recordForward = recordForward
        self.clock = clock
        self.deadlineClock = deadlineClock
        self.deadlines = deadlines
        self.version = version
    }

    /// Time since the gateway first looked, on `SuspendingClock`
    /// (CLOCK_UPTIME_RAW on Darwin, CLOCK_MONOTONIC on Linux), as a `Date`
    /// that is never compared with wall time. Setting the wall clock does
    /// not move it, so a step back cannot hold a call open; it stands still
    /// while the machine sleeps, so waking does not time out every call at
    /// once: each gets the rest of its time.
    public static let uptime: @Sendable () -> Date = {
        let origin = SuspendingClock.Instant.now
        return {
            let elapsed = origin.duration(to: .now).components
            return Date(timeIntervalSinceReferenceDate:
                TimeInterval(elapsed.seconds) + TimeInterval(elapsed.attoseconds) / 1e18)
        }
    }()

    /// A value the upstream holds from now on (a refreshed OAuth token), scrubbed like the rest.
    public mutating func addSecret(server: String, name: String, value: String) {
        guard value.isEmpty == false, upstreams[server]?.secretValues.contains(where: { $0.value == value }) == false else { return }
        upstreams[server]?.secretValues.append((name: name, value: value))
    }

    static func oauthSecrets(_ tokens: MCPOAuthTokens) -> [(name: String, value: String)] {
        [(name: "OAUTH_ACCESS_TOKEN", value: tokens.accessToken)]
            + (tokens.refreshToken.map { [(name: "OAUTH_REFRESH_TOKEN", value: $0)] } ?? [])
    }

    var prefixesTools: Bool { order.count > 1 }
    var searchMode: Bool { configuration.toolMode == .search }

    var allSettled: Bool { phases.values.allSatisfy { $0 != .starting } }

    /// Initialize every upstream.
    public mutating func start() -> [MCPGatewayOutput] {
        order.map { server in
            phases[server] = .starting
            return initialize(server)
        }
    }

    /// `initialize`, waited for up to the server's `startTimeoutSeconds`,
    /// or until `deadline` when one is given.
    mutating func initialize(_ server: String, by deadline: Date? = nil) -> MCPGatewayOutput {
        let deadline = deadline ?? deadlineClock().addingTimeInterval(startTimeout(server))
        let id = allocate(.initialize(server: server, deadline: deadline))
        return .toUpstream(server: server, message: Self.request(id: .int(id), method: "initialize", params: .object([
            "protocolVersion": .string(Self.upstreamVersion),
            "capabilities": .object([:]),
            "clientInfo": .object(["name": .string("rv-mcp-gateway"), "version": .string(version)]),
        ])))
    }

    public mutating func handle(_ input: MCPGatewayInput) -> [MCPGatewayOutput] {
        if case .gatewayStopping = input { return gatewayStopping() }
        // An elicitation answer dispatches before expiry runs: on an idle
        // gateway the user's own (possibly late) answer is the next input,
        // and expiring first would drop it silently.
        if case .client(let message) = input, message["method"] == nil,
            let key = message["id"]?.stringValue, held[key] != nil {
            return clientMessage(message) + expireHeld() + expireDeadlines() + expireLaunches() + dueRestarts()
        }
        var outputs = expireHeld() + expireDeadlines() + expireLaunches() + dueRestarts()
        switch input {
        case .client(let message): outputs += clientMessage(message)
        case .clientUnparseable: outputs.append(.toClient(Self.error(id: .null, code: -32700, message: "Parse error")))
        case .upstream(let server, let message): outputs += upstreamMessage(server, message)
        case .upstreamExited(let server): outputs += upstreamExited(server)
        case .upstreamRelaunched(let server, let launch): outputs += upstreamRelaunched(server, launch: launch)
        case .upstreamReaped(let server, let launch): upstreamReaped(server, launch: launch)
        case .upstreamUnsent(let server, let id): outputs += upstreamUnsent(server, id: id)
        case .tick, .gatewayStopping: break
        }
        return outputs
    }

    /// Fails held elicitations nobody answered in time, so prompts cannot
    /// pin their arguments — or the 64 slots — for the whole session.
    mutating func expireHeld() -> [MCPGatewayOutput] {
        let cutoff = deadlineClock().addingTimeInterval(-Self.heldLifetime)
        let expired = held.filter { $0.value.heldAt < cutoff }.sorted { $0.key < $1.key }
        guard expired.isEmpty == false else { return [] }
        var outputs: [MCPGatewayOutput] = []
        for (key, call) in expired {
            held[key] = nil
            outputs.append(.audit(MCPCallRecord(
                server: call.server, tool: call.tool, decision: .ask, argumentKeys: call.keys,
                isError: true, reason: "approval prompt was not answered in time", outcome: .declined(approvalID: key))))
            outputs.append(.toClient(Self.notification("notifications/cancelled", .object([
                "requestId": .string(key), "reason": .string("the approval prompt was not answered in time"),
            ]))))
            outputs.append(.toClient(Self.toolError(
                id: call.client,
                "rv's approval prompt for \(MCPDisplayedText.field(call.server)) tool \(MCPDisplayedText.field(call.tool)) was not answered in time; the call was not run.")))
        }
        return outputs
    }

    /// A call may run at most this many times its server's call timeout in
    /// all, so an upstream that keeps sending progress cannot hold it open
    /// forever.
    static let callTimeoutCeilingFactor: TimeInterval = 10

    /// How long `server` may take to answer `initialize`.
    func startTimeout(_ server: String) -> TimeInterval {
        TimeInterval(upstreams[server]?.definition.startTimeoutSeconds ?? MCPServerDefinition.defaultStartTimeoutSeconds)
    }

    /// How long a `tools/call` to `server` may go unanswered.
    func callTimeout(_ server: String) -> TimeInterval {
        TimeInterval(upstreams[server]?.definition.callTimeoutSeconds ?? MCPServerDefinition.defaultCallTimeoutSeconds)
    }

    static func seconds(_ interval: TimeInterval) -> String {
        interval == interval.rounded() ? String(Int(interval)) : String(interval)
    }

    /// Ends every request whose deadline passed, oldest first: an
    /// `initialize` fails its server, a `tools/list` page ends that server's
    /// part of the listing, a `tools/call` fails the client's request (it is
    /// cancelled upstream, never sent again), and a cancelled entry is
    /// forgotten.
    mutating func expireDeadlines() -> [MCPGatewayOutput] {
        let now = deadlineClock()
        var outputs: [MCPGatewayOutput] = []
        for (id, entry) in pending.filter({ $0.value.deadline <= now }).sorted(by: { $0.key < $1.key }) {
            switch entry {
            case .initialize(let server, _):
                pending[id] = nil
                let limit = Self.seconds(startTimeout(server))
                outputs += stopped(server, "it did not answer initialize within \(limit) s (its startTimeoutSeconds)")
                outputs.append(.log(
                    "MCP server \(MCPDisplayedText.field(server)) did not answer initialize within \(limit) s; stopping it "
                        + "(raise its startTimeoutSeconds in mcp.json if it needs longer to start)"))
                outputs.append(.stopUpstream(server: server))
                outputs += releaseWaiting()
            case .list(let fanout, let server, _):
                // Asked to stop, as a timed-out call is; a late page is dropped.
                pending[id] = .cancelled(server: server, until: now.addingTimeInterval(deadlines.list))
                outputs.append(.toUpstream(server: server, message: Self.notification("notifications/cancelled", .object([
                    "requestId": .int(id), "reason": .string("rv stopped waiting after \(Self.seconds(deadlines.list)) s"),
                ]))))
                outputs += listPage(
                    fanout: fanout, server: server, message: .null,
                    failure: "did not list tools within \(Self.seconds(deadlines.list)) s")
            case .call(let call):
                outputs += callTimedOut(id, call, now: now) + ping(call.server, now: now)
            case .cancelled:
                pending[id] = nil
            case .ping(let server, _):
                pending[id] = nil
                outputs += pingUnanswered(server)
            }
        }
        return outputs
    }

    /// The client is told, the upstream is asked to stop, and the record
    /// says the call was interrupted. A late answer is then dropped.
    mutating func callTimedOut(_ id: Int, _ call: Call, now: Date) -> [MCPGatewayOutput] {
        let limit = callTimeout(call.server)
        pending[id] = .cancelled(server: call.server, until: now.addingTimeInterval(limit))
        progressTokens[id] = nil
        let shownServer = MCPDisplayedText.field(call.server)
        let shownTool = MCPDisplayedText.field(call.tool)
        let reason: String, waited: String, answer: String
        if call.deadline >= call.ceiling {
            let total = Self.seconds(call.started.distance(to: call.ceiling))
            reason = "timed out: total limit of \(total) s reached"
            waited = total
            answer = "did not finish tool \(shownTool) within its total limit of \(total) s"
        } else {
            let seconds = Self.seconds(limit)
            reason = "timed out: no answer within \(seconds) s"
            waited = seconds
            answer = "did not answer tool \(shownTool) within \(seconds) s"
        }
        return [
            .audit(MCPCallRecord(
                server: call.server, tool: call.tool, decision: call.approval == nil ? .allow : .ask,
                argumentKeys: call.keys, isError: true, reason: reason,
                outcome: .interrupted(grant: call.approval?.grant))),
            .toUpstream(server: call.server, message: Self.notification("notifications/cancelled", .object([
                "requestId": .int(id), "reason": .string("rv stopped waiting after \(waited) s"),
            ]))),
            .toClient(Self.error(
                id: call.client, code: -32603,
                message: "MCP server \(shownServer) \(answer); "
                    + "rv stopped waiting. The call may still have run, so check before calling it again.")),
        ]
    }

    // MARK: Helpers

    mutating func allocate(_ entry: Pending) -> Int {
        let id = nextID
        nextID += 1
        pending[id] = entry
        return id
    }

    func scrub(_ value: JSONValue, for server: String) -> JSONValue {
        guard let secrets = upstreams[server]?.secretValues, secrets.isEmpty == false else { return value }
        return Self.scrub(value, secrets: secrets)
    }

    func scrubText(_ text: String, for server: String) -> String {
        guard let secrets = upstreams[server]?.secretValues, secrets.isEmpty == false else { return text }
        return Self.scrubText(text, secrets: secrets)
    }

    static func scrub(_ value: JSONValue, secrets: [(name: String, value: String)]) -> JSONValue {
        switch value {
        case .string(let text):
            return .string(scrubText(text, secrets: secrets))
        case .array(let items):
            return .array(items.map { scrub($0, secrets: secrets) })
        case .object(let object):
            var scrubbed = JSONObject()
            for (key, item) in object.entries {
                scrubbed[scrubText(key, secrets: secrets)] = scrub(item, secrets: secrets)
            }
            return .object(scrubbed)
        default:
            return value
        }
    }

    /// Longer secrets first, so a short value that is a prefix of a longer one
    /// cannot leave the tail. Raw and JSON-escaped spellings are both removed,
    /// including values shorter than 4 characters. Empty values are skipped.
    static func scrubText(_ text: String, secrets: [(name: String, value: String)]) -> String {
        let ordered = secrets.filter { $0.value.isEmpty == false }.sorted { lhs, rhs in
            if lhs.value.count != rhs.value.count { return lhs.value.count > rhs.value.count }
            return lhs.name < rhs.name
        }
        var text = text
        for secret in ordered {
            let raw = secret.value
            let escaped = JSONValue.escapedContent(raw)
            let forms = escaped == raw ? [raw] : [escaped, raw].sorted { $0.count > $1.count }
            let replacement = "[redacted:\(secret.name)]"
            for form in forms where text.contains(form) {
                text = text.replacingOccurrences(of: form, with: replacement)
            }
        }
        return text
    }

    static func request(id: JSONValue, method: String, params: JSONValue?) -> JSONValue {
        var object = JSONObject()
        object["jsonrpc"] = .string("2.0")
        object["id"] = id
        object["method"] = .string(method)
        if let params { object["params"] = params }
        return .object(object)
    }

    static func notification(_ method: String, _ params: JSONValue?) -> JSONValue {
        var object = JSONObject()
        object["jsonrpc"] = .string("2.0")
        object["method"] = .string(method)
        if let params { object["params"] = params }
        return .object(object)
    }

    static func result(id: JSONValue, _ result: JSONValue) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id, "result": result])
    }

    static func error(id: JSONValue, code: Int, message: String) -> JSONValue {
        .object([
            "jsonrpc": .string("2.0"), "id": id,
            "error": .object(["code": .int(code), "message": .string(message)]),
        ])
    }

    static func toolError(id: JSONValue, _ text: String) -> JSONValue {
        result(id: id, .object([
            "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
            "isError": .bool(true),
        ]))
    }
}

extension MCPCallRecord {
    /// Bounds on what one `mcp.call` event carries from the client.
    public static let maximumAuditedKeys = 64
    public static let maximumAuditedKeyBytes = 256
    public static let maximumAuditedSubjectBytes = 512
    public static let maximumAuditedReasonBytes = 1024

    /// The unified `mcp.call` audit event. An `ask` call that was granted is
    /// `allowed`, even if it then failed; one still waiting on an approval is
    /// `pending`; one refused, by the user or by rv, is `denied`.
    public func auditEvent(time: Date = Date()) -> AuditEvent {
        let audited: AuditDecision
        switch decision {
        case .allow: audited = .allowed
        case .deny: audited = .denied
        case .ask:
            switch outcome {
            case .ran, .interrupted, .forwarding: audited = .allowed
            case .awaiting: audited = .pending
            case .declined, .notRun: audited = .denied
            }
        }
        // The client chooses the tool name and the argument names, so both
        // are bounded: one call is one audit line of bounded size.
        let keys = argumentKeys.prefix(Self.maximumAuditedKeys).map { Self.bounded($0, Self.maximumAuditedKeyBytes) }
        var detail = [
            "server": Self.bounded(server, Self.maximumAuditedSubjectBytes),
            "tool": Self.bounded(tool, Self.maximumAuditedSubjectBytes),
            "policy": decision.rawValue,
            "argumentKeys": keys.joined(separator: ","),
            "isError": isError ? "true" : "false",
        ]
        if keys != Array(argumentKeys) { detail["argumentKeysTruncated"] = "true" }
        if let approvalID { detail["approval"] = Self.bounded(approvalID, Self.maximumAuditedKeyBytes) }
        if let approvedVia { detail["approvedVia"] = approvedVia.rawValue }
        if let durationMilliseconds { detail["durationMs"] = String(durationMilliseconds) }
        if case .forwarding = outcome { detail["stage"] = "forward" }
        return AuditEvent(
            time: time, kind: .mcpCall, decision: audited,
            subject: Self.bounded("\(server)/\(tool)", Self.maximumAuditedSubjectBytes),
            reason: reason.map { Self.bounded($0, Self.maximumAuditedReasonBytes) },
            source: "mcp-gateway", detail: detail)
    }

    /// The longest prefix of whole scalars that fits in `bytes` UTF-8 bytes.
    static func bounded(_ text: String, _ bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        var kept = String.UnicodeScalarView()
        var used = 0
        for scalar in text.unicodeScalars {
            let size = String(scalar).utf8.count
            guard used + size <= bytes else { break }
            kept.append(scalar)
            used += size
        }
        return String(kept)
    }
}
