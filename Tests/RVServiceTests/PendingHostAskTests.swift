import Foundation
import Testing
import RVDomain
import RVHooks
import RVIPC
import RVPolicy
@testable import RVService

/// Asks are gone from the free product: an ask-tier command with no way
/// back is a plain stop. No row waits for a person, no code is minted, and
/// a legacy spend envelope is just another consult.
@Suite("PendingHostAsk service door")
struct PendingHostAskServiceTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func PendingHostAsk_askTierStopWritesNoRow() async throws {
        let env = try IsolatedPendingHostAsk()
        defer { env.tearDown() }

        let wire = await env.runtime.dispatch(
            IPCRequest(method: .hookEvaluate(HookEvaluateParams(host: .pi, stdin: env.askStdin))),
            context: peerHookContext()
        )
        try assertPlainStop(wire)
        #expect(try await env.store.list(now: now).isEmpty)

        let ipcList = await env.runtime.dispatch(IPCRequest(method: .pendingList), context: peerServiceContext())
        guard case .pendingList(let reply) = ipcList.result else {
            Issue.record("pending list must still answer")
            return
        }
        #expect(reply.items.isEmpty)
    }

    @Test func PendingHostAsk_legacySpendEnvelopeIsAnotherPlainStop() async throws {
        let env = try IsolatedPendingHostAsk()
        defer { env.tearDown() }

        _ = await env.runtime.dispatch(
            IPCRequest(method: .hookEvaluate(HookEvaluateParams(host: .pi, stdin: env.askStdin))),
            context: peerHookContext()
        )
        let legacy = await env.runtime.dispatch(
            IPCRequest(method: .hookEvaluate(HookEvaluateParams(host: .pi, stdin: env.spendStdin))),
            context: peerHookContext()
        )
        try assertPlainStop(legacy)
        #expect(try await env.store.list(now: now).isEmpty)
    }

    @Test func PendingHostAsk_legacySpendWithUnwritableStoreStillStops() async throws {
        let env = try IsolatedPendingHostAsk()
        defer { env.tearDown() }

        try env.makeAllowOnceUnwritable()
        let legacy = await env.runtime.dispatch(
            IPCRequest(method: .hookEvaluate(HookEvaluateParams(host: .pi, stdin: env.spendStdin))),
            context: peerHookContext()
        )
        try assertPlainStop(legacy)
        #expect(try await env.store.list(now: now).isEmpty)
    }

    @Test func PendingHostAsk_missingSessionIsTheSamePlainStop() async throws {
        let env = try IsolatedPendingHostAsk()
        defer { env.tearDown() }

        let wire = await env.runtime.dispatch(
            IPCRequest(
                method: .hookEvaluate(
                    HookEvaluateParams(
                        host: .pi,
                        stdin: """
                        {"toolName":"bash","cwd":"/tmp/ws","input":{"command":"git reset --hard"}}
                        """
                    )
                )
            ),
            context: peerHookContext()
        )
        try assertPlainStop(wire)
        #expect(try await env.store.list(now: now).isEmpty)
    }

    @Test func PendingHostAsk_grokStopWritesNoRow() async throws {
        let env = try IsolatedPendingHostAsk()
        defer { env.tearDown() }

        let wire = await env.runtime.dispatch(
            IPCRequest(
                method: .hookEvaluate(
                    HookEvaluateParams(
                        host: .grok,
                        stdin: """
                        {"hookEventName":"pre_tool_use","cwd":"/tmp/ws","sessionId":"sess-grok","toolName":"run_terminal_command","toolInput":{"command":"git reset --hard"}}
                        """
                    )
                )
            ),
            context: peerHookContext()
        )
        try assertPlainStop(wire, exitCode: 0)
        #expect(try await env.store.list(now: now).isEmpty)
    }

    /// Pi exits 1 on a stop; Grok answers in JSON and exits 0.
    private func assertPlainStop(_ response: IPCResponse, exitCode: Int32 = 1) throws {
        guard case .hookEvaluate(let reply) = response.result else {
            Issue.record("expected hookEvaluate, got \(response.result)")
            throw PendingHostAskExpectation()
        }
        let json = try #require(
            JSONSerialization.jsonObject(with: Data(reply.stdout.utf8)) as? [String: Any]
        )
        #expect(json["decision"] as? String == "deny")
        #expect(reply.stdout.contains("✕ rv stopped this"))
        #expect(reply.stdout.contains("unlock") == false)
        #expect(reply.stdout.contains("\"decision\":\"allow\"") == false)
        #expect(reply.stdout.contains("\"decision\":\"ask\"") == false)
        #expect(reply.exitCode == exitCode)
    }

    private struct PendingHostAskExpectation: Error {}
}

private struct IsolatedPendingHostAsk {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let homeURL: URL
    let allowOnceDirectory: URL
    let home: HomeDirectory
    let runtime: ServiceRuntime
    let store: PendingApprovalStore
    let askStdin = """
    {"toolName":"bash","cwd":"/tmp/ws","sessionId":"sess-pi","input":{"command":"git reset --hard"}}
    """
    let spendStdin = """
    {"toolName":"bash","cwd":"/tmp/ws","sessionId":"sess-pi","input":{"command":"git reset --hard"},"hostAsk":"spend"}
    """

    init() throws {
        homeURL = try isolatedHomeDirectory()
        allowOnceDirectory = try isolatedAllowOnceDirectory()
        home = try #require(HomeDirectory(validating: homeURL.path))
        runtime = hookTestRuntime(
            home: home,
            allowOnceDirectory: allowOnceDirectory,
            clock: { Date(timeIntervalSince1970: 1_700_000_000) },
            pendingApprovals: .automatic
        )
        store = PendingApprovalStore.makeLive(home: home)
    }

    func makeAllowOnceUnwritable() throws {
        // AllowOnceStore resets directory mode to 0700 before write, so a
        // chmod is not a plant failure. A file where the store directory
        // should be makes createDirectory fail closed.
        if FileManager.default.fileExists(atPath: allowOnceDirectory.path) {
            try FileManager.default.removeItem(at: allowOnceDirectory)
        }
        try Data("not-a-directory".utf8).write(to: allowOnceDirectory)
    }

    func tearDown() {
        try? FileManager.default.removeItem(at: homeURL)
        try? FileManager.default.removeItem(at: allowOnceDirectory)
    }
}
