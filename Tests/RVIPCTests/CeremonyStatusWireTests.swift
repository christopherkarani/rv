import Foundation
import Testing
import RVDomain
import RVIPC

/// The m3 promise: typed statuses encode to byte-identical wire strings,
/// and unknown strings fail decode (closed vocabulary, HookHost-style).
struct CeremonyStatusWireTests {
    @Test func unknownStatusFailsDecode() throws {
        let hook = "{\"approvalID\":\"a\",\"status\":\"pendingReview\"}"
        #expect(throws: (any Error).self) {
            try IPCJSON.decode(UIHookStatusDTO.self, from: Data(hook.utf8))
        }
        let action = "{\"status\":\"pendingReview\"}"
        #expect(throws: (any Error).self) {
            try IPCJSON.decode(HostActionApprovalStatusReplyDTO.self, from: Data(action.utf8))
        }
        let operation = "{\"operationID\":\"\(UUID().uuidString)\",\"status\":\"pending\"}"
        #expect(throws: (any Error).self) {
            try IPCJSON.decode(UIOperationStatusDTO.self, from: Data(operation.utf8))
        }
    }

    @Test func legacyPayloadsStillDecode() throws {
        // Pre-m3 bytes (bare status strings) decode into the typed fields.
        let hook = "{\"approvalID\":\"a\",\"status\":\"allowedOnce\"}"
        #expect(try IPCJSON.decode(UIHookStatusDTO.self, from: Data(hook.utf8)).status == .allowedOnce)
        let action = "{\"status\":\"authorized\"}"
        #expect(try IPCJSON.decode(
            HostActionApprovalStatusReplyDTO.self, from: Data(action.utf8)).status == .authorized)
        let operation = "{\"operationID\":\"\(UUID().uuidString)\",\"status\":\"consumed\",\"launchResult\":\"launched\"}"
        let decoded = try IPCJSON.decode(ProposalStatusReply.self, from: Data(operation.utf8))
        #expect(decoded.status == .consumed)
        #expect(decoded.launchResult == .launched)
    }
}
