import Foundation
import RVDomain
import Testing
@testable import RVIPC

/// Redemption wire contract: commit/response codecs, keys, bounds, and
/// malformed-input rejection. DTOs are data only; decoding never implies
/// authority.
@Suite("Operator redeem wire")
struct OperatorRedeemWireRoundTripTests {
    private static let digest = String(repeating: "a", count: 64)

    private func commit(kind: String = "launchAgent") -> HostRedeemCommitDTO {
        HostRedeemCommitDTO(
            authorizationID: UUID(),
            workspaceSessionID: UUID(),
            hostID: UUID(),
            generation: UUID(),
            preparedID: UUID(),
            intentDigestHex: Self.digest,
            kind: kind,
            definitionID: kind == "launchAgent" ? "test-agent" : nil,
            revisionDigest: kind == "launchAgent" ? Self.digest : nil)
    }

    @Test func wireKeysAreNamespaced() {
        #expect(HostRedeemWire.redeemKey == "rv.host-redeem")
        #expect(HostRedeemWire.redeemKey != HostPrepareWire.prepareKey)
        #expect(HostRedeemWire.maxBodyBytes == 1_048_576)
    }

    @Test func statusReplyStaysBackwardCompatible() throws {
        // Old payloads (status only) decode with nil launch detail; new
        // payloads round-trip the attribution fields.
        let legacy = """
            {"operationID":"\(UUID().uuidString)","status":"consumed"}
            """
        let decoded = try JSONDecoder().decode(
            ProposalStatusReply.self, from: Data(legacy.utf8))
        #expect(decoded.status == .consumed)
        #expect(decoded.launchResult == nil)
        #expect(decoded.runtimeSessionID == nil)
        #expect(decoded.agentInstanceID == nil)
        let full = ProposalStatusReply(
            operationID: UUID(), status: .consumed, launchResult: .launched,
            runtimeSessionID: UUID(), agentInstanceID: UUID())
        let data = try JSONEncoder().encode(full)
        #expect(try JSONDecoder().decode(ProposalStatusReply.self, from: data) == full)
    }
}
