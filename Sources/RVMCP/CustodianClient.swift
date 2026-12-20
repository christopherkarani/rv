import Foundation
import Synchronization

/// Synchronous send-one-request seam. Nil means the custodian could not be
/// reached or did not answer; clients fail closed on it.
public typealias MCPCustodianTransport = @Sendable (MCPCustodianRequest) -> MCPCustodianResponse?

extension MCPApprovalSigning {
    /// Client side of the custodian seam: every operation is one request,
    /// and anything but the matching response case fails closed.
    public static func custodian(
        honorsGrants: Bool = true, transport: @escaping MCPCustodianTransport
    ) -> MCPApprovalSigning {
        // Words for the next signature's sheet. They travel inside that
        // `mac` request, so the custodian ends its window and asks in one
        // step: a reset sent on its own could be followed, before the
        // signature, by a sheet the person answered for something else.
        let fresh = Mutex<String?>(nil)
        return MCPApprovalSigning(
            honorsGrants: honorsGrants,
            presenceAtSigning: true,
            status: {
                guard case .status(let status)? = transport(.status) else { return .unavailable }
                return status
            },
            mac: { purpose, fields, createIfMissing in
                var request = MCPCustodianRequest.mac(
                    purpose: purpose, fields: fields, createIfMissing: createIfMissing,
                    freshReason: fresh.withLock { reason in defer { reason = nil }; return reason })
                // Words the custodian would refuse: still fresh, in its own words.
                if MCPCustodianWire.isValid(request) == false, case .mac(_, _, _, let reason?) = request,
                    MCPCustodianWire.isValid(reason: reason) == false
                {
                    request = .mac(
                        purpose: purpose, fields: fields, createIfMissing: createIfMissing,
                        freshReason: MCPCustodianWire.defaultFreshReason)
                }
                guard MCPCustodianWire.isValid(request), case .mac(let value)? = transport(request) else { return nil }
                return value
            },
            verify: { candidate, purpose, fields in
                guard let candidate else { return .forged }
                let request = MCPCustodianRequest.verify(candidate: candidate, purpose: purpose, fields: fields)
                guard MCPCustodianWire.isValid(request), case .verify(let valid)? = transport(request) else { return .noKey }
                return MCPMACVerdict(wire: valid)
            },
            beginFreshAuth: { _ = transport(.beginFreshAuth()) },
            beginFreshAuthSaying: { reason in
                _ = transport(.beginFreshAuth())
                fresh.withLock { $0 = reason }
            })
    }
}

/// Custodian side of the seam: serves mac/verify requests from a signing
/// backend whose key bytes never leave the custodian. Transport and peer
/// authorization wrap `handle`; they are not its concern.
public struct MCPCustodianKeyService: Sendable {
    public var signing: MCPApprovalSigning

    public init(signing: MCPApprovalSigning) {
        self.signing = signing
    }

    public func handle(_ request: MCPCustodianRequest) -> MCPCustodianResponse {
        guard MCPCustodianWire.isValid(request) else { return .error(.badRequest) }
        switch request {
        case .status: return .status(signing.status())
        case .beginFreshAuth(let reason):
            if let reason { signing.beginFreshAuthSaying(reason) } else { signing.beginFreshAuth() }
            return .status(signing.status())
        case .mac(let purpose, let fields, let createIfMissing, let freshReason):
            // One request, so nothing runs between ending the window and the read.
            if let freshReason { signing.beginFreshAuthSaying(freshReason) }
            return .mac(signing.mac(purpose, fields, createIfMissing))
        case .verify(let candidate, let purpose, let fields):
            return .verify(signing.verify(candidate, purpose, fields).wire)
        }
    }

    public var transport: MCPCustodianTransport {
        { self.handle($0) }
    }
}
