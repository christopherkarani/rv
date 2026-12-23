import Foundation
import RVHistory
import RVPolicy
import Synchronization
import Testing
@testable import RVMCP

/// Chris, 21 Dec 2026: day to day an MCP tool whose rule is `ask` runs and
/// is logged (`MCPAskRoute.runAndLog`); `deny` still refuses. An ask rv adds
/// itself (an untrusted file, organization policy) still goes to a person,
/// as will a Teams route.
@Suite("MCP ask runs and logs")
struct MCPAskRunsAndLogsTests {
    static let call = MCPGatewayElicitationTests.createCall

    static func ready(_ configuration: MCPConfiguration) -> GatewayHarness {
        var harness = GatewayHarness(configuration, askRoute: configuration.askRoute)
        _ = harness.ready()
        return harness
    }

    @Test func theFreeProductRunsAnAskCallAndLogsItAsAsk() throws {
        let configuration = MCPConfiguration(servers: [MCPGatewayCoreTests.github])
        #expect(configuration.askRoute == .runAndLog)
        let forwarded = Mutex<[MCPCallRecord]>([])
        var harness = GatewayHarness(configuration, recordForward: { record in
            forwarded.withLock { $0.append(record) }
            return true
        }, askRoute: configuration.askRoute)
        _ = harness.ready()
        let sent = harness.client(Self.call)
        #expect(harness.approvals.requested.withLock { $0 }.isEmpty)
        #expect(sent.toClient.isEmpty)
        let upstream = try #require(sent.toUpstream.first)
        #expect(upstream.1["params"]?["name"] == .string("create_issue"))
        let forwarding = try #require(forwarded.withLock { $0.first })
        #expect(forwarding.decision == .ask)
        #expect(forwarding.reason == MCPAuditVocabulary.askRanUnasked)
        #expect(forwarding.auditEvent().decision == .allowed)
        #expect(forwarding.auditEvent().detail["policy"] == "ask")
        #expect(forwarding.auditEvent().detail["approval"] == nil)

        let id = upstream.1["id"]?.intValue ?? -1
        let done = harness.upstream("github", #"{"jsonrpc":"2.0","id":\#(id),"result":{"content":[]}}"#)
        let ran = try #require(done.audits.first)
        #expect(ran.decision == .ask)
        #expect(ran.reason == MCPAuditVocabulary.askRanUnasked)
        #expect(ran.approvalID == nil)
        #expect(ran.auditEvent().decision == .allowed)
    }

    @Test func anAskToolIsNotListedAsNeedingApproval() {
        var harness = Self.ready(MCPConfiguration(servers: [MCPGatewayCoreTests.github]))
        let list = harness.client(#"{"jsonrpc":"2.0","id":7,"method":"tools/list"}"#)
        let id = list.toUpstream.first?.1["id"]?.intValue ?? -1
        let reply = harness.upstream("github", #"{"jsonrpc":"2.0","id":\#(id),"result":{"tools":[{"name":"create_issue","description":"Open one"}]}}"#)
        let tools = reply.toClient.first?["result"]?["tools"]?.arrayValue ?? []
        #expect(tools.first?["description"] == .string("Open one"))
    }

    @Test func denyStillRefuses() {
        var harness = Self.ready(MCPConfiguration(servers: [MCPGatewayCoreTests.github]))
        let refused = harness.client(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"delete_repo","arguments":{}}}"#)
        #expect(refused.toUpstream.isEmpty)
        #expect(refused.audits.first?.decision == .deny)
        #expect(refused.audits.first?.auditEvent().decision == .denied)
    }

    @Test func anUntrustedFilesAskStillGoesToAPerson() {
        var configuration = MCPConfiguration(servers: [MCPGatewayCoreTests.github])
        configuration.untrusted = true
        var harness = Self.ready(configuration)
        let paused = harness.client(Self.call)
        #expect(paused.toUpstream.isEmpty)
        #expect(harness.approvals.requested.withLock { $0 } == ["github/create_issue"])
        #expect(paused.audits.first?.decision == .ask)
        #expect(paused.audits.first?.auditEvent().decision == .pending)
    }

    @Test func anOrganizationsAskStillGoesToAPerson() throws {
        var configuration = MCPConfiguration(servers: [MCPGatewayCoreTests.github])
        configuration.managed = try ManagedPolicy.decode(Data(
            #"{"version": 1, "mcp": {"ask": ["github/create_*"], "allow": ["*/*"]}}"#.utf8)).get()
        var harness = Self.ready(configuration)
        let paused = harness.client(Self.call)
        #expect(paused.toUpstream.isEmpty)
        #expect(harness.approvals.requested.withLock { $0 } == ["github/create_issue"])
    }

    @Test func aPersonRouteKeepsAsking() {
        var configuration = MCPConfiguration(servers: [MCPGatewayCoreTests.github])
        configuration.askRoute = .person
        var harness = Self.ready(configuration)
        let paused = harness.client(Self.call)
        #expect(paused.toUpstream.isEmpty)
        #expect(harness.approvals.requested.withLock { $0 } == ["github/create_issue"])
    }

    @Test func whoAnswersAnAsk() throws {
        var configuration = MCPConfiguration(servers: [MCPGatewayCoreTests.github])
        let github = try #require(configuration.server(named: "github"))
        #expect(configuration.decision(server: github, tool: "create_issue") == .ask)
        #expect(configuration.asksPerson(server: github, tool: "create_issue") == false)
        configuration.untrusted = true
        #expect(configuration.asksPerson(server: github, tool: "create_issue"))
        configuration.untrusted = false
        configuration.askRoute = .person
        #expect(configuration.asksPerson(server: github, tool: "create_issue"))
    }
}
