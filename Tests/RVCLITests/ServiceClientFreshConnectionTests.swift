#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Synchronization
import Testing
import RVDomain
import RVIPC
@testable import RVIsolation
@testable import RVCLI
@testable import RVService

/// `ServiceClient`'s calls over a connection nobody has greeted, the way
/// rvd's Unix socket serves one on Linux: it answers `handshakeRequired`
/// until a hello, and runs nothing. XPC says hello by itself, so on a Mac no
/// call can forget it; `rv proposals` did, and read a running rvd as down.
@Suite("ServiceClient on a fresh connection")
struct ServiceClientFreshConnectionTests {
    /// rvd's own frame handler (`handleIncoming`) behind one connection.
    final class FreshConnection: ServiceTransport {
        private let runtime: ServiceRuntime
        private let greeted = Mutex(false)
        private let frames = Mutex(0)

        init(runtime: ServiceRuntime) { self.runtime = runtime }

        var frameCount: Int { frames.withLock { $0 } }

        func send(_ body: Data) async throws -> Data {
            frames.withLock { $0 += 1 }
            let id = UUID()
            let peer = AuthenticatedPeer(
                evidence: .socketPeer(processID: 77, effectiveUserID: UInt32(geteuid())), connectionID: id)
            let reply = await runtime.handleIncoming(
                body, handshakeOK: greeted.withLock { $0 },
                context: .captured(peer: peer, connectionID: id), sameUIDSocket: true)
            greeted.withLock { $0 = reply.handshakeAccepted }
            return reply.frame
        }

        func hello(clientSemver: String) async throws -> HelloAckView {
            let hello = Hello(protocolName: ProtocolVersion.name, clientSemver: clientSemver)
            return HelloAckView(try IPCJSON.decode(HelloAck.self, from: try await send(try IPCJSON.encode(hello))))
        }

        func invalidate() { greeted.withLock { $0 = false } }
    }

    /// Each `rv` an agent or the owner runs is a new process, so a new
    /// connection to the same rvd.
    private static func connection(to runtime: ServiceRuntime) -> (client: ServiceClient, wire: FreshConnection) {
        let wire = FreshConnection(runtime: runtime)
        return (ServiceClient(transport: wire, home: nil), wire)
    }

    @Test func whatAnAgentFiledIsListed() async throws {
        let runtime = try ProposalsCommandTests.fixture().rvd.runtime
        let version = ProtocolVersion.serviceSemver
        let filed = try await Self.connection(to: runtime).client.proposeLoosen(ProposeLoosenParams(
            change: .safetyNormal, from: "claude", cwd: nil, clientSemver: version)).get()
        let id = try #require(filed.proposal?.id)

        let (client, wire) = Self.connection(to: runtime)
        let listed = try await client.listProposals(ListProposalsParams()).get()
        #expect(listed.readable)
        #expect(listed.proposals.map(\.id) == [id])
        // The refused ask, the hello, the ask again; then the connection is greeted.
        #expect(wire.frameCount == 3)
        _ = try await client.listProposals(ListProposalsParams()).get()
        #expect(wire.frameCount == 4)

    }

    /// Linux: rvd checks the owner's password for a decline too.
    @Test func theOwnersPasswordDeclinesIt() async throws {
        let runtime = try ProposalsCommandTests.fixture(
            presence: OwnerPresence(checker: OnePassword(), authenticator: nil)).rvd.runtime
        let version = ProtocolVersion.serviceSemver
        _ = try await Self.connection(to: runtime).client.proposeLoosen(ProposeLoosenParams(
            change: .safetyNormal, from: "claude", cwd: nil, clientSemver: version)).get()
        let client = Self.connection(to: runtime).client
        let item = try #require(try await client.listProposals(ListProposalsParams()).get().proposals.first)
        func decline(_ password: String) async throws -> DecideProposalReply {
            try await Self.connection(to: runtime).client.decideProposal(DecideProposalParams(
                id: item.id, contentHash: item.contentHash, decision: .reject, proof: OwnerProof(password: password),
                clientSemver: version)).get()
        }
        let wrong = try await decline("wrong")
        #expect(wrong.outcome == .ownerRefused)
        #expect(wrong.owner?.outcome == .wrongPassword)
        #expect(try await decline("right").outcome == .rejected)
        #expect(try await client.listProposals(ListProposalsParams()).get().proposals.isEmpty)
    }

    final class OnePassword: OwnerPasswordChecking {
        func check(_ password: String) async -> Bool? { password == "right" }
    }

    /// The other call with no version of its own and no `route()` in front.
    @Test func aLaunchProposalsStatusIsAnswered() async throws {
        let runtime = try ProposalsCommandTests.fixture().rvd.runtime
        let answer = await Self.connection(to: runtime).client.proposalStatus(operationID: UUID())
        #expect(answer == .failure(.service(String(describing: IPCError.authorizationDenied))))
    }

    /// An rvd that refuses the hello is not asked again.
    @Test func aRefusedHelloEndsTheCall() async {
        let ack = HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: "9.0.0", status: .skew(.majorVersion))
        let transport = ScriptedTransport(ack: ack, responseResult: .error(.protocolSkew(.handshakeRequired)))
        let answer = await ServiceClient(transport: transport, home: nil).listProposals(ListProposalsParams())
        #expect(answer == .failure(.service(String(describing: IPCError.protocolSkew(.handshakeRequired)))))
        #expect(transport.helloCount == 1)
        #expect(transport.sendCount == 1)
        #expect(transport.invalidationCount == 1)
    }

    /// A hook has one budget for one request, and its request carries the
    /// version that greets rvd: it is never sent twice.
    @Test func aHookIsNeverSentTwice() async {
        let ack = HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: ProtocolVersion.serviceSemver, status: .ok)
        let transport = ScriptedTransport(ack: ack, responseResult: .error(.protocolSkew(.handshakeRequired)))
        _ = await ServiceClient(transport: transport, home: nil).hookEvaluate(host: .claude, stdin: "{}")
        #expect(transport.sendCount == 1)
        #expect(transport.helloCount == 0)
    }

    /// Nobody listening is the one failure that sent nothing.
    @Test func onlyNobodyListeningIsNotReachable() async {
        let ack = HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: ProtocolVersion.serviceSemver, status: .ok)
        for (error, reached) in [(ServiceTransportError.connectFailed, false), (.interrupted, true), (.timeout, true)] {
            let client = ServiceClient(transport: ScriptedTransport(ack: ack, sendError: error), home: nil)
            let answer = await client.listProposals(ListProposalsParams())
            #expect((answer == .failure(.noTransport)) != reached, "\(error)")
        }
    }

#if os(Linux)
    /// A socket that is not the owner's runtime one reports the raw miss.
    @Test func aSocketWithNobodyBehindItIsNotReachable() async {
        let path = FileManager.default.temporaryDirectory.appending(path: "rv-\(UUID().uuidString.prefix(8)).sock").path
        let client = ServiceClient(transport: UnixSocketServiceTransport(socketPath: path), home: nil)
        #expect(await client.listProposals(ListProposalsParams()) == .failure(.noTransport))
    }
#endif
}
