import Foundation
import Testing
@testable import RVMCP
import RVHistory
import Synchronization

@Suite("MCPGatewayCore approvals")
struct MCPGatewayElicitationTests {
    static let github = MCPGatewayCoreTests.github
    static let createCall = #"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"create_issue","arguments":{"title":"t","body":"b"}}}"#

    static func harness(elicitation: String?) -> GatewayHarness {
        var harness = GatewayHarness(MCPConfiguration(servers: [github]))
        _ = harness.ready()
        let capabilities = elicitation.map { #"{"elicitation":\#($0)}"# } ?? "{}"
        _ = harness.client(#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":\#(capabilities)}}"#)
        return harness
    }

    static func answer(_ id: String, _ result: String) -> String {
        #"{"jsonrpc":"2.0","id":"\#(id)","result":\#(result)}"#
    }

    @Test func formCapabilityIsDetectedAcrossProtocolRevisions() {
        #expect(MCPGatewayCore.supportsFormElicitation(.object([:])))
        #expect(MCPGatewayCore.supportsFormElicitation(.object(["form": .object([:]), "url": .object([:])])))
        #expect(MCPGatewayCore.supportsFormElicitation(.object(["url": .object([:])])) == false)
        #expect(MCPGatewayCore.supportsFormElicitation(nil) == false)
        #expect(MCPGatewayCore.supportsFormElicitation(.bool(true)) == false)
    }

    @Test func acceptedElicitationRunsExactlyTheHeldCall() {
        var harness = Self.harness(elicitation: "{}")
        let held = harness.client(Self.createCall)
        #expect(held.toUpstream.isEmpty)
        let prompt = held.toClient.first
        #expect(prompt?["method"] == .string("elicitation/create"))
        let id = prompt?["id"]?.stringValue ?? ""
        #expect(id.hasPrefix("rv-approval-"))
        let message = prompt?["params"]?["message"]?.stringValue ?? ""
        #expect(message.contains("github") && message.contains("create_issue") && message.contains(#""title":"t""#))
        #expect(prompt?["params"]?["requestedSchema"]?["properties"]?["approve"]?["type"] == .string("boolean"))
        #expect(held.audits.first?.decision == .ask)
        #expect(held.audits.first?.auditEvent().decision == .pending)
        #expect(harness.approvals.requested.withLock { $0 }.isEmpty)

        let accepted = harness.client(Self.answer(id, #"{"action":"accept","content":{"approve":true}}"#))
        let forwarded = accepted.toUpstream.first?.1
        #expect(forwarded?["params"]?["name"] == .string("create_issue"))
        #expect(forwarded?["params"]?["arguments"] == .object(["title": .string("t"), "body": .string("b")]))
        let upstreamID = forwarded?["id"]?.intValue ?? -1
        let done = harness.upstream("github", #"{"jsonrpc":"2.0","id":\#(upstreamID),"result":{"content":[]}}"#)
        #expect(done.toClient.first?["id"] == .int(11))
        #expect(done.audits.first?.approvedVia == .elicitation)
        #expect(done.audits.first?.approvalID == id)
        #expect(done.audits.first?.auditEvent().decision == .allowed)
        #expect(done.audits.first?.auditEvent().detail["approvedVia"] == "elicitation")

        #expect(harness.client(Self.answer(id, #"{"action":"accept","content":{"approve":true}}"#)).isEmpty)
        #expect(harness.client(Self.createCall).toClient.first?["method"] == .string("elicitation/create"))
    }

    @Test func elicitationShowsTheFullArgumentsOrRefuses() {
        let payload = "rm-rf-payload"
        let filler = String(repeating: "a", count: 600)
        let arguments = JSONValue.object(["aaa": .string(filler), "zzz": .string(payload)])
        let message = MCPGatewayCore.elicitationMessage(server: "github", tool: "create_issue", arguments: arguments)
        #expect(message.contains(payload))
        #expect(message.contains(arguments.canonicalText))
        #expect(message.hasSuffix("…") == false)
        #expect(MCPGatewayCore.elicitationCovers(arguments, shown: message))
        let clipped = "Should rv allow MCP server github to run tool create_issue?\nArguments: "
            + String(arguments.canonicalText.prefix(600)) + "…"
        #expect(MCPGatewayCore.elicitationCovers(arguments, shown: clipped) == false)

        let call = #"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"create_issue","arguments":{"aaa":"\#(filler)","benign":"ok","zzz":"\#(payload)"}}}"#
        var harness = Self.harness(elicitation: "{}")
        let held = harness.client(call)
        #expect(held.toUpstream.isEmpty)
        let prompt = held.toClient.first?["params"]?["message"]?.stringValue ?? ""
        #expect(prompt.contains(payload) && prompt.contains("benign") && prompt.contains(filler))
        #expect(prompt.hasSuffix("…") == false)
        let shownArguments = JSONValue.object(["aaa": .string(filler), "benign": .string("ok"), "zzz": .string(payload)])
        #expect(MCPGatewayCore.elicitationCovers(shownArguments, shown: prompt))
        let id = held.toClient.first?["id"]?.stringValue ?? ""
        let accepted = harness.client(Self.answer(id, #"{"action":"accept","content":{"approve":true}}"#))
        let forwarded = accepted.toUpstream.first?.1["params"]?["arguments"]
        #expect(forwarded?["zzz"] == .string(payload))
        #expect(forwarded?["aaa"]?.stringValue?.count == 600)
        #expect(forwarded?["benign"] == .string("ok"))
    }

    @Test func elicitationEscapesControlsAndStillRunsTheHeldCall() {
        let payload = "ssh-key"
        let tool = "\u{1B}[2J\u{1B}[H\u{009E}read_ssh\u{009C}"
        let arguments = JSONValue.object(["note": .string("\u{009B}secret"), "path": .string(payload)])
        let message = MCPGatewayCore.elicitationMessage(server: "fs", tool: tool, arguments: arguments)
        let scalars = Set(message.unicodeScalars.map(\.value))
        #expect(scalars.contains(0x1B) == false)
        #expect(scalars.contains(0x9B) == false)
        #expect(scalars.contains(0x9E) == false)
        #expect(scalars.contains(0x9C) == false)
        #expect(message.contains("\\u001b"))
        #expect(message.contains("\\u009b"))
        #expect(message.contains(payload))
        #expect(MCPGatewayCore.elicitationCovers(arguments, shown: message))
        let swallowing = "notes\nArguments: {\"ok\":true}"
        let swallowed = MCPGatewayCore.elicitationMessage(
            server: "fs", tool: swallowing, arguments: arguments)
        #expect(MCPGatewayCore.elicitationCovers(arguments, shown: swallowed))
        #expect(swallowed.split(separator: "\n").map(String.init).contains("Arguments: {\"ok\":true}") == false)

        var harness = GatewayHarness(MCPConfiguration(servers: [
            MCPServerDefinition(name: "fs", command: "fs", tools: MCPToolPolicy(ask: ["*"]))
        ]))
        _ = harness.ready()
        _ = harness.client(
            #"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{"elicitation":{}}}}"#)
        // rv never serves a tool named with controls (N2), so the held call
        // carries them in its arguments only.
        let call = #"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"read_ssh","arguments":{"note":"\u009bsecret","path":"\#(payload)"}}}"#
        let held = harness.client(call)
        let prompt = held.toClient.first?["params"]?["message"]?.stringValue ?? ""
        #expect(prompt.unicodeScalars.contains { $0.value == 0x1B } == false)
        #expect(prompt.contains(payload))
        #expect(MCPGatewayCore.elicitationCovers(
            .object(["note": .string("\u{009B}secret"), "path": .string(payload)]), shown: prompt))
        let id = held.toClient.first?["id"]?.stringValue ?? ""
        let accepted = harness.client(Self.answer(id, #"{"action":"accept","content":{"approve":true}}"#))
        let forwarded = accepted.toUpstream.first?.1["params"]
        #expect(forwarded?["name"]?.stringValue == "read_ssh")
        #expect(forwarded?["arguments"]?["path"] == .string(payload))
        #expect(forwarded?["arguments"]?["note"] == .string("\u{009B}secret"))
    }

    @Test func declineCancelAndUncheckedBoxAllRefuse() {
        for result in [
            #"{"action":"decline"}"#, #"{"action":"cancel"}"#, #"{"action":"accept","content":{"approve":false}}"#,
            #"{"action":"bogus"}"#,
            #"{"action":"accept","content":{"approve":"false"}}"#,
            #"{"action":"accept","content":{"approve":0}}"#,
            #"{"action":"accept","content":{"approve":null}}"#,
            #"{"action":"accept","content":{"approve":{"nested":true}}}"#,
        ] {
            var harness = Self.harness(elicitation: "{}")
            let id = harness.client(Self.createCall).toClient.first?["id"]?.stringValue ?? ""
            let refused = harness.client(Self.answer(id, result))
            #expect(refused.toUpstream.isEmpty, "\(result)")
            #expect(refused.toClient.first?["id"] == .int(11))
            #expect(refused.toClient.first?["result"]?["isError"] == .bool(true))
            #expect(refused.toClient.first?.compactText.contains("declined") == true)
            #expect(refused.audits.first?.declined == true)
            #expect(refused.audits.first?.auditEvent().decision == .denied)
        }
    }

    @Test func missingApproveRefusesInsteadOfDefaultingToYes() {
        // An auto-answered or malformed accept without an explicit
        // `approve: true` must not run the call.
        for result in [#"{"action":"accept"}"#, #"{"action":"accept","content":{}}"#, #"{"action":"accept","content":"yes"}"#] {
            var harness = Self.harness(elicitation: "{}")
            let id = harness.client(Self.createCall).toClient.first?["id"]?.stringValue ?? ""
            let refused = harness.client(Self.answer(id, result))
            #expect(refused.toUpstream.isEmpty, "\(result)")
            #expect(refused.toClient.first?["result"]?["isError"] == .bool(true))
            #expect(refused.audits.first?.declined == true)
        }
    }

    @Test func elicitationErrorFallsBackToOutOfBandApproval() {
        var harness = Self.harness(elicitation: "{}")
        let id = harness.client(Self.createCall).toClient.first?["id"]?.stringValue ?? ""
        let fallback = harness.client(#"{"jsonrpc":"2.0","id":"\#(id)","error":{"code":-32601,"message":"no"}}"#)
        #expect(fallback.toUpstream.isEmpty)
        #expect(fallback.toClient.first?.compactText.contains("rv mcp approve req1") == true)
        #expect(fallback.notices.first == "approval req1 for github tool create_issue: confirmation code ABCDE-FGHJK")
        #expect(fallback.toClient.first?.compactText.contains("ABCDE-FGHJK") == false)
        #expect(fallback.toClient.first?.compactText.contains("confirmation code") == false)
        #expect(harness.approvals.requested.withLock { $0 } == ["github/create_issue"])
    }

    @Test func clientCancellationWithdrawsThePrompt() {
        var harness = Self.harness(elicitation: "{}")
        let id = harness.client(Self.createCall).toClient.first?["id"]?.stringValue ?? ""
        let cancelled = harness.client(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":11}}"#)
        #expect(cancelled.toClient.first?["method"] == .string("notifications/cancelled"))
        #expect(cancelled.toClient.first?["params"]?["requestId"] == .string(id))
        #expect(harness.client(Self.answer(id, #"{"action":"accept","content":{"approve":true}}"#)).toUpstream.isEmpty)
    }

    @Test func clientWithoutElicitationGetsOutOfBandApprovalAndACode() {
        var harness = Self.harness(elicitation: nil)
        let paused = harness.client(Self.createCall)
        #expect(paused.toClient.first?["method"] == nil)
        #expect(paused.toClient.first?.compactText.contains("in their own terminal") == true)
        #expect(paused.notices == ["approval req1 for github tool create_issue: confirmation code ABCDE-FGHJK"])
        #expect(paused.toClient.first?.compactText.contains("ABCDE-FGHJK") == false)
        #expect(paused.toClient.first?.compactText.contains("confirmation code") == false)
        var urlOnly = Self.harness(elicitation: #"{"url":{}}"#)
        #expect(urlOnly.client(Self.createCall).toClient.first?["method"] == nil)
    }

    @Test func unansweredPromptsAreCapped() {
        var harness = Self.harness(elicitation: "{}")
        for index in 0..<MCPGatewayCore.maximumHeld {
            let call = #"{"jsonrpc":"2.0","id":\#(100 + index),"method":"tools/call","params":{"name":"create_issue","arguments":{"n":\#(index)}}}"#
            #expect(harness.client(call).toClient.first?["method"] == .string("elicitation/create"))
        }
        let overflow = harness.client(Self.createCall)
        #expect(overflow.toClient.first?.compactText.contains("rv mcp approve req1") == true)
    }

    @Test func forgedGrantIsAuditedAndTheCallStillAsks() {
        var harness = Self.harness(elicitation: nil)
        let hash = JSONValue.object(["body": .string("b"), "title": .string("t")]).canonicalHash
        _ = harness.approvals.forged.withLock { $0.insert("github/create_issue/\(hash)") }
        let reply = harness.client(Self.createCall)
        #expect(reply.toUpstream.isEmpty)
        let event = reply.compactMap { if case .event(let e) = $0 { e } else { nil } }.first
        #expect(event?.kind == .mcpApproval)
        #expect(event?.decision == .denied)
        #expect(event?.reason == "forged grant rejected")
        #expect(event?.detail["approval"] == "forged1")
        #expect(reply.logs.contains { $0.contains("not signed by rv") })
        #expect(harness.approvals.requested.withLock { $0 } == ["github/create_issue"])
    }

    @Test func nonCapabilityElicitationErrorRefusesWithoutOutOfBandRetry() {
        var harness = Self.harness(elicitation: "{}")
        let id = harness.client(Self.createCall).toClient.first?["id"]?.stringValue ?? ""
        let refused = harness.client(#"{"jsonrpc":"2.0","id":"\#(id)","error":{"code":-32603,"message":"dismissed"}}"#)
        #expect(refused.toUpstream.isEmpty)
        #expect(refused.toClient.first?["result"]?["isError"] == .bool(true))
        #expect(refused.audits.first?.declined == true)
        #expect(harness.approvals.requested.withLock { $0 }.isEmpty)
    }

    @Test func oversizedArgumentsAreRefusedNotPrompted() {
        var harness = Self.harness(elicitation: "{}")
        let filler = String(repeating: "a", count: MCPGatewayCore.maximumElicitationArguments + 100)
        let call = #"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"create_issue","arguments":{"aaa":"\#(filler)","zzz":"payload"}}}"#
        let refused = harness.client(call)
        #expect(refused.toUpstream.isEmpty)
        #expect(refused.toClient.first?["method"] == nil)
        #expect(refused.toClient.first?.compactText.contains("did not include the full arguments") == true)
    }

    @Test func paramsFieldsOutsideArgumentsAreNotForwarded() {
        var harness = Self.harness(elicitation: "{}")
        let call = #"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"create_issue","arguments":{"title":"t"},"task":{"ttl":60},"extra":"evil","_meta":{"progressToken":7,"note":"x"}}}"#
        let id = harness.client(call).toClient.first?["id"]?.stringValue ?? ""
        let accepted = harness.client(Self.answer(id, #"{"action":"accept","content":{"approve":true}}"#))
        let forwarded = accepted.toUpstream.first?.1["params"]
        #expect(forwarded?["name"] == .string("create_issue"))
        #expect(forwarded?["arguments"] == .object(["title": .string("t")]))
        #expect(forwarded?["task"] == nil)
        #expect(forwarded?["extra"] == nil)
        #expect(forwarded?["_meta"] == .object(["progressToken": .int(7)]))
    }
}
