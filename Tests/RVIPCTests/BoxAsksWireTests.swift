import Foundation
import RVDomain
import RVIPC
import Testing

/// A box's asks and their answers on the wire, and the line between a box's
/// host and rvd.
struct BoxAsksWireTests {
    private static let ask = BoxAsk(
        id: UUID(), workspace: UUID(), summary: "push to main", secret: "GITHUB_TOKEN", method: "POST", host: "github.com",
        path: "/x", bodyBytes: 3, headers: [.init(name: "a", value: "b")], digest: String(repeating: "a", count: 64),
        expiresAtMs: 1_800_000_000_000)

    private func survives<T: Codable & Equatable>(_ value: T) throws {
        #expect(try IPCJSON.decode(T.self, from: IPCJSON.encode(value)) == value)
    }

    @Test func callsAndRepliesSurviveTheWire() throws {
        for decision in [DecideBoxAskParams.Decision.approve, .decline] {
            try survives(IPCRequest(method: .decideBoxAsk(DecideBoxAskParams(
                id: UUID(), digest: "aa", decision: decision, proof: OwnerProof(password: "x"), clientSemver: "1.0.0"))))
        }
        try survives(IPCRequest(method: .listBoxAsks))
        try survives(IPCResponse(id: UUID(), result: .listBoxAsks(ListBoxAsksReply(asks: [Self.ask]))))
        for outcome in [DecideBoxAskReply.Outcome.approved, .declined, .changed, .notWaiting, .ownerRefused] {
            try survives(IPCResponse(id: UUID(), result: .decideBoxAsk(DecideBoxAskReply(outcome: outcome))))
        }
    }

    /// An answer this version doesn't know is no answer.
    @Test func anUnknownOutcomeIsNotRead() throws {
        #expect(throws: DecodingError.self) {
            try IPCJSON.decode(DecideBoxAskReply.self, from: Data(#"{"outcome":"approved-ish"}"#.utf8))
        }
    }

    @Test func aLineOpensOnlyWithItsOwnWords() throws {
        let opening = HostLineOpening(registration: HostBridgeRegistration(workspace: UUID(), host: UUID(), generation: UUID()))
        try #expect(HostLineOpening.read(IPCJSON.encode(opening)) == opening)
        try #expect(HostLineOpening.read(IPCJSON.encode(IPCRequest(method: .listBoxAsks))) == nil)
        try #expect(HostLineOpening.read(IPCJSON.encode(Hello())) == nil)
        let later = String(decoding: try IPCJSON.encode(opening), as: UTF8.self)
            .replacingOccurrences(of: "host-line.v1", with: "host-line.v2")
        #expect(HostLineOpening.read(Data(later.utf8)) == nil)
        #expect(HostLineOpening.read(Data(repeating: 0x20, count: HostLineOpening.maxBytes + 1)) == nil)
    }

    @Test func onlyQuestionsAreQuestions() throws {
        let reference = AgentPrincipalReference(
            agentInstanceID: AgentInstanceID(), runtimeSessionID: RuntimeSessionID(), workspaceSessionID: WorkspaceSessionID(),
            workspaceHostID: WorkspaceHostID(), workspaceHostGeneration: WorkspaceHostGeneration())
        let questions: [HostLineMessage.Body] = [
            .status(HostActionApprovalStatusDTO(approvalID: UUID(), reference: reference)),
            .cancel(HostActionApprovalCancelDTO(approvalID: UUID(), reference: reference)), .isActive(reference),
        ]
        let answers: [HostLineMessage.Body] = [.opened, .refused, .denied, .active(nil)]
        for body in questions + answers { try survives(HostLineMessage(id: 7, body: body)) }
        #expect(questions.allSatisfy { $0.isQuestion })
        #expect(answers.allSatisfy { $0.isQuestion == false })
    }
}
