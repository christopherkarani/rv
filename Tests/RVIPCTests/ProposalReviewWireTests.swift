import Foundation
import Testing
import RVDomain
import RVIPC

/// The proposal-review wire (F2 seam of K2): every request and reply
/// round-trips, an ambiguous frame fails, and a list row carries only the
/// id, who, rv's title, status and expiry.
struct ProposalReviewWireTests {
    private let id = ProposalID(number: 7)
    private let wall = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func requestsRoundTrip() throws {
        let cases: [UIProposalBridgeRequest] = [
            .proposalList,
            .proposalBind(id: id),
            .proposalComplete(UIProposalCompletion(challengeID: UUID(), id: id, decision: .approve, outcome: .authenticated)),
            .proposalComplete(UIProposalCompletion(challengeID: UUID(), id: id, decision: .reject, outcome: nil)),
            .proposalRelease(id: id),
        ]
        for request in cases {
            #expect(try IPCJSON.decode(UIProposalBridgeRequest.self, from: IPCJSON.encode(request)) == request)
        }
    }

    @Test func repliesRoundTripInTheIPCEnvelope() throws {
        let item = UIProposalItemDTO(
            id: id, fingerprint: "a7c8351f02b9", from: "claude", cwd: "/tmp/ws", looser: "pack core.git is turned off",
            packs: ["core.git"], agentSays: nil, promptText: "approve rv proposal p-7", status: .waiting,
            createdWall: wall, expiresWall: wall)
        let results: [IPCResult] = [
            .uiProposalList(UIProposalListDTO(
                items: [UIProposalSummaryDTO(id: id, from: "claude", title: "turn off pack core.git", status: .expired,
                    expiresWall: wall)],
                omitted: 2)),
            .uiProposalChallengeBundle(UIProposalChallengeBundleDTO(
                challenge: UIProposalChallengeDTO(
                    challengeID: UUID(), id: id, uiConnectionID: UUID(), issuedWall: wall, advisoryLifetimeSeconds: 300),
                item: item)),
            .uiProposalChallengeBundle(UIProposalChallengeBundleDTO(challenge: nil, item: item)),
            .uiProposalStatus(UIProposalStatusDTO(id: id, status: .applyFailed, problem: "disk full")),
        ]
        for result in results {
            let response = IPCResponse(id: UUID(), result: result)
            #expect(try IPCJSON.decode(IPCResponse.self, from: IPCJSON.encode(response)) == response)
        }
    }

    @Test func anAmbiguousOrUnknownFrameFails() {
        #expect(throws: (any Error).self) {
            try IPCJSON.decode(UIProposalBridgeRequest.self, from: Data(#"{"proposalList":{},"proposalRelease":"p-1"}"#.utf8))
        }
        #expect(throws: (any Error).self) {
            try IPCJSON.decode(UIProposalBridgeRequest.self, from: Data(#"{"proposalApply":"p-1"}"#.utf8))
        }
        #expect(throws: (any Error).self) {
            try IPCJSON.decode(UIProposalDecision.self, from: Data(#""alwaysApprove""#.utf8))
        }
    }

    @Test func aListRowCarriesNoChangeText() throws {
        let row = UIProposalSummaryDTO(id: id, from: "claude", title: "turn off 2 packs", status: .waiting, expiresWall: wall)
        let keys = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as? [String: Any]).keys
        #expect(Set(keys) == ["id", "from", "title", "status", "expiresWall"])
    }
}
