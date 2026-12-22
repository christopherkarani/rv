import Foundation

/// Wire shapes between an approvals client and the custodian that holds
/// the key. No request or response can carry key material: clients send
/// purposes and fields, the custodian returns MAC strings and verdicts.
public enum MCPMACPurpose: String, Sendable, Codable, CaseIterable {
    case grant
    case code
    case argumentKeys = "argument-keys"
    case mcpJSON = "mcp.json"
}

public enum MCPCustodianRequest: Sendable, Equatable, Codable {
    case status
    /// `freshReason`: end any reusable authentication and read the key
    /// for this signature with a sheet saying it, in this one request, so
    /// no other key use can land between the two (or stand in for the
    /// sheet). Nil reuses the window as before; the bytes are unchanged then.
    case mac(purpose: MCPMACPurpose, fields: [String], createIfMissing: Bool, freshReason: String? = nil)
    case verify(candidate: String?, purpose: MCPMACPurpose, fields: [String])
    /// Invalidate any reusable authentication in the custodian, so the
    /// next key use in this operation prompts exactly once. Prompt-free
    /// itself; answers with `.status`. `reason` finishes the Touch ID
    /// sheet's sentence for that key use ("RVApprovals is trying to
    /// <reason>."); nil keeps the custodian's own words. Optional, so the
    /// bytes of a request without one are what they were.
    case beginFreshAuth(reason: String? = nil)
}

public enum MCPCustodianError: String, Sendable, Equatable, Codable {
    case unauthorized
    case unavailable
    case badRequest
    case internalError
}

public enum MCPCustodianResponse: Sendable, Equatable, Codable {
    case status(MCPApprovalKeyStatus)
    case mac(String?)
    /// Nil means the custodian has no key to judge with; false means forged.
    /// Kept as `Bool?` so the bytes on the wire do not change; the Swift
    /// API reads it as `MCPMACVerdict`.
    case verify(Bool?)
    case error(MCPCustodianError)
}

/// Two-hop handshake, mirroring rvd's Hello/HelloAck: the discovery
/// listener answers only this and hands back an anonymous endpoint; the
/// action listener requires it before any request. Custodian-local types —
/// the shared IPC envelope is deliberately not extended for them.
public struct MCPCustodianHello: Sendable, Equatable, Codable {
    public var hello: Bool
    public var protocolVersion: String

    public init(protocolVersion: String = MCPCustodianWire.protocolVersion) {
        self.hello = true
        self.protocolVersion = protocolVersion
    }

    private enum CodingKeys: String, CodingKey {
        case hello
        case protocolVersion = "protocol"
    }
}

public struct MCPCustodianHelloAck: Sendable, Equatable, Codable {
    public var ok: Bool
    public var protocolVersion: String

    public init(ok: Bool, protocolVersion: String = MCPCustodianWire.protocolVersion) {
        self.ok = ok
        self.protocolVersion = protocolVersion
    }

    private enum CodingKeys: String, CodingKey {
        case ok
        case protocolVersion = "protocol"
    }
}

/// Bounds on every custodian request, enforced on both sides of the seam.
/// `MCPMACPurpose` is the whole wire vocabulary: the custodian-internal
/// enrollment check is not a member, so it cannot be decoded off the wire.
public enum MCPCustodianWire {
    public static let protocolVersion = "rv.mcp-custodian.v2"
    /// Mach service, bundle id, and LaunchAgent label are one name.
    public static let machServiceName = "dev.rv.mcp-custodian"
    /// XPC dictionary key carrying hello/request/response JSON.
    public static let xpcDataKey = "rv.mcp-custodian"
    /// XPC dictionary key carrying the anonymous action endpoint.
    public static let xpcEndpointKey = "rv.custodian-endpoint"
    /// Keychain access-group suffix; the full group is the custodian's own
    /// team prefix plus this suffix.
    public static let accessGroupSuffix = "dev.rv.mcp-custodian"
    public static let maximumFields = 16
    public static let maximumFieldBytes = 64 * 1024
    public static let maximumCandidateBytes = 128
    /// Fresh signing whose words the custodian would refuse.
    public static let defaultFreshReason = "sign an rv change"
    /// The Touch ID sheet's words: one short line.
    public static let maximumReasonCharacters = 80

    public static func isValid(_ request: MCPCustodianRequest) -> Bool {
        switch request {
        case .status: true
        case .beginFreshAuth(let reason): reason.map(isValid(reason:)) ?? true
        case .mac(_, let fields, _, let freshReason):
            isValid(fields: fields, candidate: nil) && (freshReason.map(isValid(reason:)) ?? true)
        case .verify(let candidate, _, let fields): isValid(fields: fields, candidate: candidate)
        }
    }

    /// One printable line of at most `maximumReasonCharacters`: no control
    /// characters, so a caller cannot push its own lines into the sheet.
    static func isValid(reason: String) -> Bool {
        let unprintable: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator]
        let scalars = reason.unicodeScalars
        return scalars.isEmpty == false && scalars.count <= maximumReasonCharacters
            && scalars.allSatisfy { unprintable.contains($0.properties.generalCategory) == false }
    }

    static func isValid(fields: [String], candidate: String?) -> Bool {
        guard fields.count <= maximumFields else { return false }
        guard fields.reduce(0, { $0 + $1.utf8.count }) <= maximumFieldBytes else { return false }
        if let candidate, candidate.utf8.count > maximumCandidateBytes { return false }
        return true
    }
}
