import Foundation
import Testing
import RVDomain
@testable import RVIPC

struct PendingAndRuleRoundTripTests {
    private let id = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!

    private var identity: ApprovalIdentity {
        ApprovalIdentity(
            session: SessionID(validating: "sess")!,
            agent: .pi
        )
    }

    private var listItem: PendingListItem {
        PendingListItem(
            id: ApprovalID(rawValue: "ask-1"),
            host: .pi,
            folder: "ws",
            actionKind: "git push",
            fingerprint: ActionFingerprint(rawValue: "shell:git"),
            sessionSuffix: "ab12",
            identity: identity
        )
    }

    @Test func pendingListReplyFrame_bytesMatchGoldenAndOmitsCommand() throws {
        let reply = PendingListReply(generation: 3, items: [listItem])
        let response = IPCResponse(id: id, result: .pendingList(reply))
        let data = try IPCJSON.encode(response)
        let golden =
            #"{"id":"AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE","protocol":"rv.ipc.v1","result":{"pendingList":{"generation":3,"items":[{"actionKind":"git push","fingerprint":"shell:git","folder":"ws","host":"pi","id":"ask-1","identity":{"agent":"pi","session":"sess"},"sessionSuffix":"ab12"}]}}}"#
        #expect(String(data: data, encoding: .utf8) == golden)
        #expect(try IPCJSON.decode(IPCResponse.self, from: data) == response)

        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["protocol"] as? String == ProtocolVersion.name)
        #expect(ProtocolVersion.name == "rv.ipc.v1")
        let result = try #require(object["result"] as? [String: Any])
        let body = try #require(result["pendingList"] as? [String: Any])
        let items = try #require(body["items"] as? [[String: Any]])
        let item = try #require(items.first)
        #expect(item["command"] == nil)
        #expect(item["supportingCommand"] == nil)
        #expect(item["createdAt"] == nil)
        #expect(item["now"] == nil)
        #expect(String(data: data, encoding: .utf8)?.contains("isDenied") == false)
        #expect(String(data: data, encoding: .utf8)?.contains("\"command\"") == false)
    }

    @Test func pendingResolveRequestFrame_bytesMatchGolden() throws {
        let params = PendingResolveParams(
            id: ApprovalID(rawValue: "ask-1"),
            decision: .allowOnce,
            fingerprint: ActionFingerprint(rawValue: "shell:git"),
            identity: identity
        )
        let request = IPCRequest(id: id, method: .pendingResolve(params))
        let data = try IPCJSON.encode(request)
        let golden =
            #"{"id":"AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE","method":{"pendingResolve":{"decision":"allowOnce","fingerprint":"shell:git","id":"ask-1","identity":{"agent":"pi","session":"sess"}}},"protocol":"rv.ipc.v1"}"#
        #expect(String(data: data, encoding: .utf8) == golden)
        #expect(try IPCJSON.decode(IPCRequest.self, from: data) == request)
    }

    @Test(arguments: ["createRule", "alwaysAllow", "", "maybe"])
    func pendingResolve_rejectsInvalidDecision(_ decision: String) throws {
        let payload = try JSONSerialization.data(withJSONObject: [
            "id": "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
            "protocol": ProtocolVersion.name,
            "method": [
                "pendingResolve": [
                    "id": "ask-1",
                    "decision": decision,
                    "fingerprint": "shell:git",
                    "identity": ["session": "sess", "agent": "pi"],
                ]
            ],
        ])
        do {
            _ = try IPCJSON.decode(IPCRequest.self, from: payload)
            Issue.record("pendingResolve decision \(decision) must fail decode")
        } catch let error as DecodingError {
            guard case .dataCorrupted = error else {
                Issue.record("expected dataCorrupted, got \(error)")
                return
            }
        }
    }

    @Test(arguments: [
        (["session": "sess", "agent": "not-a-host"], "unknown agent"),
        (["session": "", "agent": "pi"], "empty session"),
    ])
    func pendingResolve_rejectsUnrepresentableIdentity(
        identity: [String: String],
        reason: String
    ) throws {
        let payload = try JSONSerialization.data(withJSONObject: [
            "id": "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
            "protocol": ProtocolVersion.name,
            "method": [
                "pendingResolve": [
                    "id": "ask-1",
                    "decision": "deny",
                    "fingerprint": "shell:git",
                    "identity": identity,
                ]
            ],
        ])
        #expect(throws: DecodingError.self, "\(reason)") {
            try IPCJSON.decode(IPCRequest.self, from: payload)
        }
    }

    @Test func pendingResolve_missingDecisionFailsDecode() throws {
        let payload = try JSONSerialization.data(withJSONObject: [
            "id": "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
            "protocol": ProtocolVersion.name,
            "method": [
                "pendingResolve": [
                    "id": "ask-1",
                    "fingerprint": "shell:git",
                    "identity": ["session": "sess", "agent": "pi"],
                ]
            ],
        ])
        #expect(throws: DecodingError.self) {
            try IPCJSON.decode(IPCRequest.self, from: payload)
        }
    }

    @Test(arguments: ["deny", "allowOnce", "", "Always"])
    func rulePolarity_rejectsUnknownStrings(_ raw: String) throws {
        let payload = try JSONSerialization.data(withJSONObject: [
            "id": "ask-1",
            "polarity": raw,
        ])
        do {
            _ = try IPCJSON.decode(RulePreviewParams.self, from: payload)
            Issue.record("RulePolarity \(raw) must fail decode")
        } catch let error as DecodingError {
            guard case .dataCorrupted = error else {
                Issue.record("expected dataCorrupted, got \(error)")
                return
            }
        }
    }

    @Test func oldEvaluateAndHookEvaluateEnvelopes_stillDecodeOnV1() throws {
        let request = EvaluationRequest(
            command: ShellCommand(rawValue: "git reset --hard"),
            enabledPacks: dayOnePackIDs
        )
        let evaluateRequest = IPCRequest(id: id, method: .evaluate(EvaluateParams(request: request)))
        let requestData = try IPCJSON.encode(evaluateRequest)
        let decodedRequest = try IPCJSON.decode(IPCRequest.self, from: requestData)
        #expect(decodedRequest == evaluateRequest)
        guard case .evaluate(let params) = decodedRequest.method else {
            Issue.record("old evaluate request must still decode as evaluate")
            return
        }
        #expect(params.clientSemver == nil)

        let evaluateResponse = IPCResponse(
            id: id,
            result: .evaluate(
                EvaluateReply(result: EvaluationResult(outcome: .plain, matchingView: "git status"))
            )
        )
        let responseData = try IPCJSON.encode(evaluateResponse)
        #expect(try IPCJSON.decode(IPCResponse.self, from: responseData) == evaluateResponse)

        let hookRequest = IPCRequest(
            id: id,
            method: .hookEvaluate(HookEvaluateParams(host: .grok, stdin: #"{"tool":"Bash"}"#))
        )
        #expect(try IPCJSON.decode(IPCRequest.self, from: IPCJSON.encode(hookRequest)) == hookRequest)
    }

    private func assertNoCommandKeys(
        _ object: Any,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        switch object {
        case let dict as [String: Any]:
            #expect(dict["command"] == nil, sourceLocation: sourceLocation)
            #expect(dict["supportingCommand"] == nil, sourceLocation: sourceLocation)
            for value in dict.values {
                assertNoCommandKeys(value, sourceLocation: sourceLocation)
            }
        case let array as [Any]:
            for value in array {
                assertNoCommandKeys(value, sourceLocation: sourceLocation)
            }
        default:
            break
        }
    }
}
