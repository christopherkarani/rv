import Foundation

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
