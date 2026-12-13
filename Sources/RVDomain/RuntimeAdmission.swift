import Foundation

/// Unguessable secret for one contained runtime.
///
/// `RuntimeSessionID` names the launch. This value proves the caller received
/// the channel RV granted to that launch. A 32-byte token is not a session id
/// and is not accepted from a short or non-hex string.
///
/// Step 8 (F3): a capability proves CHANNEL authority only. It never proves
/// agent principal authority — that is `AuthenticatedAgentContext`. Sensitive
/// operations require both where applicable; a capability alone must never
/// become Secrets/MCP authority.
public struct RuntimeCapability: Hashable, Sendable, Equatable {
    public let rawValue: String

    public init() {
        var generator = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: 32)
        for index in bytes.indices {
            bytes[index] = UInt8.random(in: 0...255, using: &generator)
        }
        rawValue = bytes.map { $0.paddedDigits(width: 2, radix: 16) }.joined()
    }

    public init?(validating rawValue: String) {
        let hex = rawValue.lowercased()
        guard hex.count == 64, hex.allSatisfy(\.isHexDigit) else { return nil }
        self.rawValue = hex
    }

    public func matches(_ other: RuntimeCapability) -> Bool {
        let left = Array(rawValue.utf8)
        let right = Array(other.rawValue.utf8)
        guard left.count == right.count, left.count == 64 else { return false }
        var difference: UInt8 = 0
        for index in left.indices {
            difference |= left[index] ^ right[index]
        }
        return difference == 0
    }
}

/// One admission attempt inside a runtime session.
///
/// The contained agent picks this id. RV remembers it after the request is
/// authenticated so the same bytes cannot perform the side effect twice.
public struct RuntimeActionRequestID: Hashable, Sendable, Equatable {
    public let rawValue: UUID

    public init() {
        rawValue = UUID()
    }

    public init?(validating text: String) {
        guard let rawValue = UUID(uuidString: text) else { return nil }
        self.rawValue = rawValue
    }
}

/// Session id echoed by an untrusted request.
///
/// This is not `RuntimeSessionID`. Parsing one does not mint a runtime and
/// does not authenticate the caller.
package struct RuntimeSessionClaim: Hashable, Sendable, Equatable {
    package let rawValue: UUID

    package init?(validating text: String) {
        guard let rawValue = UUID(uuidString: text) else { return nil }
        self.rawValue = rawValue
    }
}

/// Whether RV still accepts actions for a channel it created.
public enum RuntimeAdmissionPhase: Sendable, Equatable {
    case active
    case finished
}

/// RV-held binding between one launch and the secret granted on its channel.
///
/// Workspace, host, and backend come from the session RV recorded. They are
/// not fields the agent may supply.
public struct RuntimeChannelBinding: Sendable, Equatable {
    public var session: RuntimeSession
    public let capability: RuntimeCapability
    public var phase: RuntimeAdmissionPhase
    package var consumedRequestIDs: Set<RuntimeActionRequestID>
    public var consumedFingerprints: Set<ActionFingerprint>
    /// Agent Instance this channel is bound to, set once at establishment.
    /// Nil is a pre-establishment or legacy channel: capability, session, and
    /// replay checks still apply, and no principal check runs. A set binding
    /// requires the caller to present the matching live trusted context.
    public var agentInstanceID: AgentInstanceID?

    public init(
        session: RuntimeSession,
        capability: RuntimeCapability,
        phase: RuntimeAdmissionPhase = .active,
        consumedRequestIDs: Set<RuntimeActionRequestID> = [],
        consumedFingerprints: Set<ActionFingerprint> = [],
        agentInstanceID: AgentInstanceID? = nil
    ) {
        self.session = session
        self.capability = capability
        self.phase = phase
        self.consumedRequestIDs = consumedRequestIDs
        self.consumedFingerprints = consumedFingerprints
        self.agentInstanceID = agentInstanceID
    }

    public func finished() -> RuntimeChannelBinding {
        var copy = self
        copy.phase = .finished
        return copy
    }
}

/// Facts RV uses to normalize an admitted command.
///
/// `policyWorkspace` is the launch plan's workspace. A request payload cannot
/// replace it.
public struct RuntimeAdmissionSubject: Sendable, Equatable {
    public var session: RuntimeSession
    public var policyWorkspace: WorkingDirectory
    /// Trusted principal context resolved by RV from live registry state.
    /// Request payloads carry no principal fields, so nothing the agent sends
    /// can replace this. Nil on pre-establishment and legacy channels.
    public var agent: AuthenticatedAgentContext?

    public init(
        session: RuntimeSession,
        policyWorkspace: WorkingDirectory,
        agent: AuthenticatedAgentContext? = nil
    ) {
        self.session = session
        self.policyWorkspace = policyWorkspace
        self.agent = agent
    }
}

/// What the agent asked for. This is not a canonical HTTP action and not a permit.
public enum RuntimeRequestedAction: Sendable, Equatable {
    case shell(ShellCommand)
    case http(method: String, url: String)
}

/// Untrusted action after a successful decode. Holding one is not authority.
public struct RuntimeActionFrame: Sendable, Equatable {
    public var version: Int
    public var requestID: RuntimeActionRequestID
    public var capability: RuntimeCapability
    package var claimedSession: RuntimeSessionClaim
    public var action: RuntimeRequestedAction

    package init(
        version: Int,
        requestID: RuntimeActionRequestID,
        capability: RuntimeCapability,
        claimedSession: RuntimeSessionClaim,
        action: RuntimeRequestedAction
    ) {
        self.version = version
        self.requestID = requestID
        self.capability = capability
        self.claimedSession = claimedSession
        self.action = action
    }
}

public enum RuntimeAdmissionDecodeError: Error, Sendable, Equatable {
    case malformed
    case oversized
}

public enum RuntimeAdmissionRejection: String, Sendable, Equatable, Codable {
    case unknownSession
    case inactiveSession
    case invalidCapability
    case impersonation
    case malformed
    case replay
    case channelClosed
    /// Step 8 (F3): an identity-required operation arrived without a live
    /// authenticated principal — the binding names no instance, or no
    /// trusted context was presented. Never downgrades to capability-only.
    case principalRequired
}

public enum RuntimeAdmissionEvaluationError: Error, Sendable, Equatable {
    case failed
}

public enum RuntimeAdmissionExecutorError: String, Error, Sendable, Equatable {
    case unavailable
    case compileFailed
    case spawnFailed
    case notEstablished
    case cancelled
}

/// Wire outcome. Policy denial, ask, evaluation failure, and executor failure
/// are different cases. None of the failure cases is an executed action.
public enum RuntimeAdmissionResponse: Sendable, Equatable {
    case executed(exitStatus: Int32)
    case denied(Deny)
    case pending(ApprovalReason)
    case rejected(RuntimeAdmissionRejection)
    case evaluationFailed
    case approvalUnavailable
    case executorFailed(RuntimeAdmissionExecutorError)
    case http(HTTPExecutionReceipt)
    case httpFailed(HTTPOpenFailure)
}

public enum RuntimeAdmissionAuthorization: String, Sendable, Equatable, Codable {
    case allowed
    case pending
    case denied
    case rejected
    case evaluationFailed
    case approvalUnavailable
    case executorFailed
}

/// What an HTTP admission attempt records: the request, never its query
/// string, and the status once one came back. All of it or none of it: an
/// event either is an HTTP attempt or is not.
public struct RuntimeHTTPEvidence: Sendable, Equatable {
    public var method: String
    /// The query-stripped resource (`HTTPDestination.auditedResource`).
    public var destination: String
    public var address: String?
    public var queryPresent: Bool
    /// Set when a response (or a refused redirect) came back.
    public var status: Int?

    public init(method: String, destination: String, address: String?, queryPresent: Bool, status: Int? = nil) {
        self.method = method
        self.destination = destination
        self.address = address
        self.queryPresent = queryPresent
        self.status = status
    }

    /// The evidence an HTTP action carries; nil for any other action.
    public init?(of action: ProposedAction) {
        guard case .http(let http) = action else { return nil }
        self.init(
            method: http.method.rawValue,
            destination: http.destination.auditedResource,
            address: http.destination.address?.presentation,
            queryPresent: http.destination.query != nil)
    }
}

/// Structured evidence for one admission attempt. Not the denial ledger.
public struct RuntimeAdmissionEvent: Sendable, Equatable, Codable {
    public var session: String?
    public var requestID: String?
    public var fingerprint: String?
    public var authorization: RuntimeAdmissionAuthorization
    public var executionAttempted: Bool
    public var result: RuntimeAdmissionResult
    /// Present for an HTTP attempt. The query string is not stored.
    public var http: RuntimeHTTPEvidence?
    /// Parent workspace RV recorded for this runtime. The agent does not supply it.
    public var workspace: String?
    /// Agent Instance this attempt was attributed to: the trusted context's
    /// instance when one was presented, else the RV-held channel binding.
    /// Descriptive only; possessing it grants nothing.
    public var agentInstance: String?
    /// Agent Definition of the presented trusted context, when any.
    public var agentDefinition: String?
    /// Unix seconds, stamped by the file writer so in-memory evidence stays comparable.
    public var recordedAt: Double?

    public init(
        session: String?,
        requestID: String?,
        fingerprint: String?,
        authorization: RuntimeAdmissionAuthorization,
        executionAttempted: Bool,
        result: RuntimeAdmissionResult,
        http: RuntimeHTTPEvidence? = nil,
        workspace: String? = nil,
        agentInstance: String? = nil,
        agentDefinition: String? = nil
    ) {
        self.session = session
        self.requestID = requestID
        self.fingerprint = fingerprint
        self.authorization = authorization
        self.executionAttempted = executionAttempted
        self.result = result
        self.http = http
        self.workspace = workspace
        self.agentInstance = agentInstance
        self.agentDefinition = agentDefinition
    }

    // The row stays flat (`httpMethod`, `httpDestination`, ...), byte for
    // byte as before. A row with only some of the request fields is refused.
    enum CodingKeys: String, CodingKey {
        case session, requestID, fingerprint, authorization, executionAttempted, result
        case httpMethod, httpDestination, httpAddress, httpQueryPresent, httpStatus
        case workspace, agentInstance, agentDefinition, recordedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        session = try c.decodeIfPresent(String.self, forKey: .session)
        requestID = try c.decodeIfPresent(String.self, forKey: .requestID)
        fingerprint = try c.decodeIfPresent(String.self, forKey: .fingerprint)
        authorization = try c.decode(RuntimeAdmissionAuthorization.self, forKey: .authorization)
        executionAttempted = try c.decode(Bool.self, forKey: .executionAttempted)
        result = try c.decode(RuntimeAdmissionResult.self, forKey: .result)
        let method = try c.decodeIfPresent(String.self, forKey: .httpMethod)
        let destination = try c.decodeIfPresent(String.self, forKey: .httpDestination)
        let address = try c.decodeIfPresent(String.self, forKey: .httpAddress)
        let queryPresent = try c.decodeIfPresent(Bool.self, forKey: .httpQueryPresent)
        let status = try c.decodeIfPresent(Int.self, forKey: .httpStatus)
        if let method, let destination, let queryPresent {
            http = RuntimeHTTPEvidence(
                method: method, destination: destination, address: address, queryPresent: queryPresent, status: status)
        } else if method == nil, destination == nil, address == nil, queryPresent == nil, status == nil {
            http = nil
        } else {
            throw DecodingError.dataCorruptedError(
                forKey: .httpMethod, in: c,
                debugDescription: "an HTTP attempt records method, destination and query flag together")
        }
        workspace = try c.decodeIfPresent(String.self, forKey: .workspace)
        agentInstance = try c.decodeIfPresent(String.self, forKey: .agentInstance)
        agentDefinition = try c.decodeIfPresent(String.self, forKey: .agentDefinition)
        recordedAt = try c.decodeIfPresent(Double.self, forKey: .recordedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(session, forKey: .session)
        try c.encodeIfPresent(requestID, forKey: .requestID)
        try c.encodeIfPresent(fingerprint, forKey: .fingerprint)
        try c.encode(authorization, forKey: .authorization)
        try c.encode(executionAttempted, forKey: .executionAttempted)
        try c.encode(result, forKey: .result)
        try c.encodeIfPresent(http?.method, forKey: .httpMethod)
        try c.encodeIfPresent(http?.destination, forKey: .httpDestination)
        try c.encodeIfPresent(http?.address, forKey: .httpAddress)
        try c.encodeIfPresent(http?.queryPresent, forKey: .httpQueryPresent)
        try c.encodeIfPresent(http?.status, forKey: .httpStatus)
        try c.encodeIfPresent(workspace, forKey: .workspace)
        try c.encodeIfPresent(agentInstance, forKey: .agentInstance)
        try c.encodeIfPresent(agentDefinition, forKey: .agentDefinition)
        try c.encodeIfPresent(recordedAt, forKey: .recordedAt)
    }
}

/// The one outcome of an admission attempt. The wire response, the event's
/// authorization, and the shell's next step are all derived from it.
public enum RuntimeAdmissionOutcome: Sendable, Equatable {
    /// The gate allowed the action; the shell must perform it. No wire
    /// response exists until it has run.
    case execute(AllowedAction)
    /// A final answer for the runtime.
    case answer(RuntimeAdmissionResponse)
    /// The host parked this ASK for a human decision: the answer arrives
    /// later, asynchronously, so no wire response exists now. The carried
    /// reason is the gate's pending reason the park superseded. Set only by
    /// the host session layer, never by the gate.
    case deferred(pending: ApprovalReason)

    /// Authorization the event records at gate time.
    var authorization: RuntimeAdmissionAuthorization {
        switch self {
        case .execute: .allowed
        case .answer(let response): response.authorization
        case .deferred: .pending
        }
    }
}

public struct RuntimeAdmissionDecision: Sendable, Equatable {
    public var binding: RuntimeChannelBinding?
    public var outcome: RuntimeAdmissionOutcome
    public var event: RuntimeAdmissionEvent

    public init(
        binding: RuntimeChannelBinding?,
        outcome: RuntimeAdmissionOutcome,
        event: RuntimeAdmissionEvent
    ) {
        self.binding = binding
        self.outcome = outcome
        self.event = event
    }

    /// Set only when the shell must perform the side effect.
    public var execute: AllowedAction? {
        if case .execute(let allowed) = outcome { return allowed }
        return nil
    }

    /// The wire answer. Nil while the shell still owes an execution, and
    /// for a parked ASK, whose answer is written later by its waiter.
    public var response: RuntimeAdmissionResponse? {
        switch outcome {
        case .execute, .deferred: nil
        case .answer(let response): response
        }
    }

    public var responseDeferred: Bool {
        if case .deferred = outcome { return true }
        return false
    }
}

extension RuntimeAdmissionResponse {
    /// Authorization that evidence records for this answer.
    public var authorization: RuntimeAdmissionAuthorization {
        switch self {
        case .executed, .http: .allowed
        case .denied: .denied
        case .pending: .pending
        case .rejected: .rejected
        case .evaluationFailed: .evaluationFailed
        case .approvalUnavailable: .approvalUnavailable
        case .executorFailed, .httpFailed: .executorFailed
        }
    }
}

enum RuntimeAdmissionAuthentication: Sendable, Equatable {
    case reject(RuntimeAdmissionDecision)
    case accept(RuntimeActionFrame)
}

/// Fail-closed admission gate.
///
/// Calls `AgentAuthorization.decide` and `AgentAuthorization.step`. It does
/// not call `HookAuthorization` or `PolicyGate`, and it does not treat a
/// session id as a credential.
///
/// Step 8 (F3): `submitLegacy` is the LEGACY capability-only door. A binding
/// with `agentInstanceID == nil` authenticates on channel facts alone and
/// must never mediate sensitive operations — future Secrets/MCP layers
/// must call `submitIdentityRequired`, which refuses principal-less
/// channels instead of silently downgrading to capability-only.
public enum RuntimeAdmissionGate {
    /// Identity-required privileged admission (Step 8 F3).
    ///
    /// Sensitive mediated operations enter here, never via `submitLegacy`. The
    /// channel must name an instance (`binding.agentInstanceID != nil`)
    /// and the caller must present the freshly resolved trusted context
    /// for it; otherwise the request is rejected with `.principalRequired`
    /// before any proposal, policy evaluation, or action execution. No
    /// downgrade to capability-only ever happens.
    ///
    /// Liveness, binding match (exact instance, runtime/session, workspace),
    /// capability match, and replay protection are enforced by the shared
    /// authentication below, fed by the existing Step 7 principal
    /// resolution (`AgentInstanceRegistry.context(forBinding:)`). Nothing
    /// here performs its own principal lookup.
    public static func submitIdentityRequired(
        binding: inout RuntimeChannelBinding?,
        frame: Result<RuntimeActionFrame, RuntimeAdmissionDecodeError>,
        policy: EffectiveActionPolicy = .empty,
        approvalFor: (RuntimeActionRequestID, PendingAuthorization) -> Result<
            ApprovalDecision, AgentApprovalError
        >? = { _, _ in
            nil
        },
        agentContext: AuthenticatedAgentContext? = nil,
        propose: (RuntimeActionFrame) -> Result<ProposedAction, RuntimeAdmissionEvaluationError>
    ) -> RuntimeAdmissionDecision {
        // No channel at all keeps the existing unknown-session rejection.
        // A channel that names no principal — or a named principal with
        // no presented context — is the principal-less case: reject here,
        // before any proposal or policy work, never downgrading.
        // Liveness/validity of a PRESENTED context is enforced downstream
        // by the shared authentication (inactive → .inactiveSession),
        // keeping the precise rejection reason; the pre-guard only needs
        // presence because absence is the downgrade case.
        guard binding != nil else {
            return submitLegacy(
                binding: &binding,
                frame: frame,
                policy: policy,
                approvalFor: approvalFor,
                agentContext: agentContext,
                propose: propose
            )
        }
        if binding?.agentInstanceID == nil || agentContext == nil {
            let requestID = frame.successValue?.requestID.rawValue.uuidString
            // Step 8 (F3 re-review): attribute to the channel/binding only.
            // A presented context the binding does not name is smuggled, not
            // trusted — stamping it into audit fields would misattribute the
            // rejection to a principal that never authenticated.
            return stamp(
                reject(
                    binding: binding,
                    requestID: requestID,
                    reason: .principalRequired
                ),
                agentContext: nil
            )
        }
        return submitLegacy(
            binding: &binding,
            frame: frame,
            policy: policy,
            approvalFor: approvalFor,
            agentContext: agentContext,
            propose: propose
        )
    }

    public static func submitLegacy(
        binding: inout RuntimeChannelBinding?,
        frame: Result<RuntimeActionFrame, RuntimeAdmissionDecodeError>,
        policy: EffectiveActionPolicy = .empty,
        approvalFor: (RuntimeActionRequestID, PendingAuthorization) -> Result<
            ApprovalDecision, AgentApprovalError
        >? = { _, _ in
            nil
        },
        agentContext: AuthenticatedAgentContext? = nil,
        propose: (RuntimeActionFrame) -> Result<ProposedAction, RuntimeAdmissionEvaluationError>
    ) -> RuntimeAdmissionDecision {
        switch authenticate(binding: binding, frame: frame, agentContext: agentContext) {
        case .reject(let decision):
            binding = decision.binding
            return stamp(decision, agentContext: agentContext)
        case .accept(let accepted):
            guard var active = binding else {
                return stamp(
                    reject(
                        binding: nil,
                        requestID: accepted.requestID.rawValue.uuidString,
                        reason: .unknownSession
                    ),
                    agentContext: agentContext
                )
            }
            let decision = authorize(
                binding: &active,
                frame: accepted,
                proposal: propose(accepted),
                policy: policy,
                approvalFor: approvalFor
            )
            binding = decision.binding
            return stamp(decision, agentContext: agentContext)
        }
    }

    static func authenticate(
        binding: RuntimeChannelBinding?,
        frame: Result<RuntimeActionFrame, RuntimeAdmissionDecodeError>,
        agentContext: AuthenticatedAgentContext? = nil
    ) -> RuntimeAdmissionAuthentication {
        guard let binding else {
            let requestID = frame.successValue?.requestID.rawValue.uuidString
            return .reject(
                reject(
                    binding: nil,
                    requestID: requestID,
                    reason: .unknownSession
                )
            )
        }
        guard binding.phase == .active else {
            let requestID = frame.successValue?.requestID.rawValue.uuidString
            return .reject(
                reject(
                    binding: binding,
                    requestID: requestID,
                    reason: .inactiveSession
                )
            )
        }
        let decoded: RuntimeActionFrame
        switch frame {
        case .failure:
            return .reject(
                reject(
                    binding: binding,
                    requestID: nil,
                    reason: .malformed
                )
            )
        case .success(let value):
            decoded = value
        }
        let requestID = decoded.requestID.rawValue.uuidString
        guard decoded.version == RuntimeAdmissionCodec.version else {
            return .reject(
                reject(
                    binding: binding,
                    requestID: requestID,
                    reason: .malformed
                )
            )
        }
        guard binding.capability.matches(decoded.capability) else {
            return .reject(
                reject(
                    binding: binding,
                    requestID: requestID,
                    reason: .invalidCapability
                )
            )
        }
        guard decoded.claimedSession.rawValue == binding.session.id.rawValue else {
            return .reject(
                reject(
                    binding: binding,
                    requestID: requestID,
                    reason: .impersonation
                )
            )
        }
        if let bound = binding.agentInstanceID {
            guard let context = agentContext else {
                return .reject(
                    reject(
                        binding: binding,
                        requestID: requestID,
                        reason: .principalRequired
                    )
                )
            }
            guard context.validity == .active else {
                return .reject(
                    reject(
                        binding: binding,
                        requestID: requestID,
                        reason: .inactiveSession
                    )
                )
            }
            guard context.instance.id == bound,
                context.instance.runtimeSessionID == binding.session.id,
                context.instance.workspaceSessionID == binding.session.workspaceSessionID
            else {
                return .reject(
                    reject(
                        binding: binding,
                        requestID: requestID,
                        reason: .impersonation
                    )
                )
            }
        }
        if binding.consumedRequestIDs.contains(decoded.requestID) {
            return .reject(
                reject(
                    binding: binding,
                    requestID: requestID,
                    reason: .replay
                )
            )
        }
        return .accept(decoded)
    }

    static func authorize(
        binding: inout RuntimeChannelBinding,
        frame: RuntimeActionFrame,
        proposal: Result<ProposedAction, RuntimeAdmissionEvaluationError>,
        policy: EffectiveActionPolicy,
        approvalFor: (RuntimeActionRequestID, PendingAuthorization) -> Result<
            ApprovalDecision, AgentApprovalError
        >?
    ) -> RuntimeAdmissionDecision {
        let requestID = frame.requestID.rawValue.uuidString
        binding.consumedRequestIDs.insert(frame.requestID)
        let action: ProposedAction
        switch proposal {
        case .failure:
            return make(
                binding: binding,
                requestID: requestID,
                fingerprint: nil,
                outcome: .answer(.evaluationFailed),
                result: .evaluationFailed
            )
        case .success(let proposed):
            action = proposed
        }
        let http = RuntimeHTTPEvidence(of: action)
        let authorization = AgentAuthorization.decide(
            action: action,
            policy: policy
        )
        let approval: Result<ApprovalDecision, AgentApprovalError>?
        if case .pending(let pending) = authorization {
            approval = approvalFor(frame.requestID, pending)
        } else {
            approval = nil
        }
        switch AgentAuthorization.step(authorization, approval: approval) {
        case .execute(let allowed):
            if binding.consumedFingerprints.contains(allowed.action.fingerprint) {
                return reject(
                    binding: binding,
                    requestID: requestID,
                    reason: .replay,
                    fingerprint: allowed.action.fingerprint.rawValue
                )
            }
            binding.consumedFingerprints.insert(allowed.action.fingerprint)
            return make(
                binding: binding,
                requestID: requestID,
                fingerprint: allowed.action.fingerprint.rawValue,
                outcome: .execute(allowed),
                result: .authorized,
                http: http
            )
        case .denied(let denied):
            return make(
                binding: binding,
                requestID: requestID,
                fingerprint: action.fingerprint.rawValue,
                outcome: .answer(.denied(denied.deny)),
                result: .denied(denied.deny.ruleID),
                http: http
            )
        case .awaitingApproval(let pending):
            return make(
                binding: binding,
                requestID: requestID,
                fingerprint: action.fingerprint.rawValue,
                outcome: .answer(.pending(pending.reason.ledgerReason)),
                result: .pending(pending.reason.ledgerReason),
                http: http
            )
        case .approvalFailed:
            return make(
                binding: binding,
                requestID: requestID,
                fingerprint: action.fingerprint.rawValue,
                outcome: .answer(.approvalUnavailable),
                result: .approvalEnded(.unavailable),
                http: http
            )
        }
    }

    /// Attributes the attempt to the presented principal only when the
    /// RV-held binding names that same instance (verified identity: the
    /// context matched the channel). A presented context the binding does
    /// not name is smuggled, not trusted — stamping it would misattribute
    /// an impersonation rejection to a principal that never authenticated.
    /// Unverified attempts stamp the binding's instance with no definition.
    /// Request bytes name no principal either way. Legacy channels stamp nils.
    private static func stamp(
        _ decision: RuntimeAdmissionDecision,
        agentContext: AuthenticatedAgentContext?
    ) -> RuntimeAdmissionDecision {
        var stamped = decision
        let verified = agentContext.flatMap { context in
            decision.binding?.agentInstanceID == context.instance.id ? context : nil
        }
        stamped.event.agentInstance =
            verified?.instance.id.rawValue.uuidString
            ?? decision.binding?.agentInstanceID?.rawValue.uuidString
        stamped.event.agentDefinition = verified?.instance.definitionID.rawValue
        return stamped
    }

    private static func reject(
        binding: RuntimeChannelBinding?,
        requestID: String?,
        reason: RuntimeAdmissionRejection,
        fingerprint: String? = nil
    ) -> RuntimeAdmissionDecision {
        make(
            binding: binding,
            requestID: requestID,
            fingerprint: fingerprint,
            outcome: .answer(.rejected(reason)),
            result: .rejected(reason)
        )
    }

    private static func make(
        binding: RuntimeChannelBinding?,
        requestID: String?,
        fingerprint: String?,
        outcome: RuntimeAdmissionOutcome,
        result: RuntimeAdmissionResult,
        http: RuntimeHTTPEvidence? = nil
    ) -> RuntimeAdmissionDecision {
        RuntimeAdmissionDecision(
            binding: binding,
            outcome: outcome,
            event: RuntimeAdmissionEvent(
                session: binding?.session.id.rawValue.uuidString,
                requestID: requestID,
                fingerprint: fingerprint,
                authorization: outcome.authorization,
                executionAttempted: false,
                result: result,
                http: http,
                workspace: binding?.session.workspaceSessionID.rawValue.uuidString
            )
        )
    }
}

private extension Result {
    var successValue: Success? {
        if case .success(let value) = self { return value }
        return nil
    }
}
