#if os(Linux)
import Foundation
import Glibc
import RVDomain
import RVIPC
import RVIsolationCore
import Synchronization
import Testing
@testable import RVIsolation
@testable import RVService

/// The line between a box's host and rvd, and the owner's answer on it. The
/// question each test asks is the same: can anything but the owner's own yes
/// let a held request go?
@Suite(.serialized, .timeLimit(.minutes(2)))
struct HostLineTests {
    private static func decision(
        _ ask: BoxAsk, _ decision: DecideBoxAskParams.Decision, digest: String? = nil,
        password: String? = HostLineRVD.password
    ) -> DecideBoxAskCall {
        DecideBoxAskCall(params: DecideBoxAskParams(
            id: ask.id, digest: digest ?? ask.digest, decision: decision, proof: password.map(OwnerProof.init(password:)),
            clientSemver: ProtocolVersion.serviceSemver))
    }

    private static func ask(
        _ client: HostLineClient, _ fixture: HostLineFixture, _ action: ProposedAction = HostLineFixture.request()
    ) async -> CreatedActionApproval? {
        let subject = fixture.subject
        return await offPool {
            client.createApproval(subject: subject, action: action, reason: .reviewAsk, policyContext: "secret")
        }
    }

    // MARK: The owner's answer

    @Test func aYesWithThePasswordLetsExactlyThatRequestGoOnce() async throws {
        let fixture = try HostLineFixture()
        defer { fixture.remove() }
        let rvd = try HostLineRVD(fixture)
        defer { rvd.listener.stop() }
        let client = try fixture.client()
        let action = HostLineFixture.request()
        let approval = try #require(await Self.ask(client, fixture, action))
        #expect(await offPool { client.approvalStatus(approval) } == .pending)

        let asks = try #require(await rvd.call(ListBoxAsksCall(), at: fixture.socket)).asks
        let shown = try #require(asks.first)
        #expect(asks.count == 1)
        #expect(shown.id == approval.approvalID)
        #expect(shown.workspace == fixture.authority.workspace.rawValue)
        #expect(shown.summary == "push to main in acme/api")
        #expect(shown.headers == [.init(name: "content-type", value: "application/x-git-receive-pack-request")])
        #expect([shown.secret, shown.method, shown.host, shown.path]
            == ["GITHUB_TOKEN", "POST", "github.com", "/acme/api.git/git-receive-pack"])
        #expect(shown.digest == CanonicalActionDigest.sha256Hex(of: action))

        // Nothing but the password of the owner, for what was shown.
        let digest = CanonicalActionDigest.sha256Hex(of: action)
        for (call, outcome) in [
            (Self.decision(shown, .approve, password: "a guess"), DecideBoxAskReply.Outcome.ownerRefused),
            (Self.decision(shown, .approve, password: nil), .ownerRefused),
            (Self.decision(shown, .decline, password: "a guess"), .ownerRefused),
            (Self.decision(shown, .approve, digest: String(repeating: "0", count: 64)), .changed),
        ] {
            #expect(try await rvd.call(call, at: fixture.socket)?.outcome == outcome)
            #expect(await offPool { client.approvalStatus(approval) } == .pending)
            #expect(await offPool { client.consumeApproval(approval, actionDigestHex: digest) } == false)
        }

        #expect(try await rvd.call(Self.decision(shown, .approve), at: fixture.socket)?.outcome == .approved)
        #expect(await offPool { client.approvalStatus(approval) } == .authorized)
        #expect(await offPool { client.consumeApproval(approval, actionDigestHex: String(repeating: "0", count: 64)) } == false)
        #expect(try await rvd.call(ListBoxAsksCall(), at: fixture.socket)?.asks.isEmpty == true)
    }

    @Test func aYesIsSpentByTheFirstRequest() async throws {
        let fixture = try HostLineFixture()
        defer { fixture.remove() }
        let rvd = try HostLineRVD(fixture)
        defer { rvd.listener.stop() }
        let client = try fixture.client()
        let action = HostLineFixture.request(summary: nil)
        let digest = CanonicalActionDigest.sha256Hex(of: action)
        let approval = try #require(await Self.ask(client, fixture, action))
        let shown = try #require(await rvd.call(ListBoxAsksCall(), at: fixture.socket)?.asks.first)
        #expect(shown.summary == nil)
        #expect(shown.isUpload == false)
        #expect(try await rvd.call(Self.decision(shown, .approve), at: fixture.socket)?.outcome == .approved)
        #expect(await offPool { client.consumeApproval(approval, actionDigestHex: digest) })
        #expect(await offPool { client.consumeApproval(approval, actionDigestHex: digest) } == false)
        #expect(try await rvd.call(Self.decision(shown, .approve), at: fixture.socket)?.outcome == .notWaiting)
    }

    /// The question about a new site is no request of its own.
    @Test func anUploadQuestionIsNamedAsOne() async throws {
        let fixture = try HostLineFixture()
        defer { fixture.remove() }
        let rvd = try HostLineRVD(fixture)
        defer { rvd.listener.stop() }
        let secret = "\(SecretRequestAction.noKey): upload to a new host"
        let client = try fixture.client()
        #expect(await Self.ask(client, fixture, HostLineFixture.request("", secret: secret)) != nil)
        #expect(try await rvd.call(ListBoxAsksCall(), at: fixture.socket)?.asks.map(\.isUpload) == [true])
    }

    @Test func aNoIsFinal() async throws {
        let fixture = try HostLineFixture()
        defer { fixture.remove() }
        let rvd = try HostLineRVD(fixture)
        defer { rvd.listener.stop() }
        let client = try fixture.client()
        let approval = try #require(await Self.ask(client, fixture))
        let shown = try #require(await rvd.call(ListBoxAsksCall(), at: fixture.socket)?.asks.first)
        #expect(try await rvd.call(Self.decision(shown, .decline), at: fixture.socket)?.outcome == .declined)
        #expect(await offPool { client.approvalStatus(approval) } == .denied)
        #expect(try await rvd.call(Self.decision(shown, .approve), at: fixture.socket)?.outcome == .notWaiting)
        let digest = shown.digest
        #expect(await offPool { client.consumeApproval(approval, actionDigestHex: digest) } == false)
    }

    // MARK: No rvd, or the wrong one

    @Test func withoutRVDEverythingIsRefusedAtOnce() async throws {
        let fixture = try HostLineFixture()
        defer { fixture.remove() }
        let client = try fixture.client()
        let start = ContinuousClock.now
        #expect(await Self.ask(client, fixture) == nil)
        #expect(start.duration(to: .now) < .seconds(2))
    }

    /// The program at the socket is not the installed rvd: it hears nothing.
    @Test func aStrangerInRVDsPlaceIsToldNothing() async throws {
        let fixture = try HostLineFixture()
        defer { fixture.remove() }
        let heard = Mutex(0)
        let stranger = try FakeRVD(fixture) { socket in
            var byte: UInt8 = 0
            let count = recv(socket, &byte, 1, 0)
            heard.withLock { $0 += max(count, 0) }
        }
        defer { stranger.stop() }
        let client = try fixture.client(trustsRVD: false)
        #expect(await Self.ask(client, fixture) == nil)
        stranger.waitUntilServed()
        #expect(heard.withLock { $0 } == 0)
    }

    @Test func anRVDThatNeverAnswersIsANo() async throws {
        let fixture = try HostLineFixture()
        defer { fixture.remove() }
        let silent = try FakeRVD(fixture) { socket in
            var byte: UInt8 = 0
            while recv(socket, &byte, 1, 0) > 0 {}
        }
        defer { silent.stop() }
        let client = try fixture.client(secondsToOpen: 1)
        let start = ContinuousClock.now
        #expect(await Self.ask(client, fixture) == nil)
        #expect(start.duration(to: .now) < .seconds(5))
    }

    /// rvd opens the line and then stops answering: the ask, its state and
    /// the owner's yes are all "no" when the time is up.
    @Test func anRVDThatStopsAnsweringIsANo() async throws {
        let fixture = try HostLineFixture()
        defer { fixture.remove() }
        let stuck = try FakeRVD(fixture) { socket in
            guard FakeRVD.open(socket) else { return }
            while (try? UnixFrameIO.readFrame(fd: socket)) != nil {}
        }
        defer { stuck.stop() }
        let client = try fixture.client(limit: .milliseconds(300))
        let approval = CreatedActionApproval(approvalID: UUID(), continuationID: UUID(), subject: fixture.subject)
        let start = ContinuousClock.now
        #expect(await Self.ask(client, fixture) == nil)
        #expect(await offPool { client.approvalStatus(approval) } == nil)
        #expect(await offPool { client.consumeApproval(approval, actionDigestHex: "00") } == false)
        #expect(start.duration(to: .now) < .seconds(10))
    }

    /// The next ask finds the new rvd; what waited at the old one is gone.
    @Test func afterRVDRestartsTheNextAskReachesTheNewOne() async throws {
        let fixture = try HostLineFixture()
        defer { fixture.remove() }
        let old = try FakeRVD(fixture) { socket in _ = FakeRVD.open(socket) }
        let client = try fixture.client(limit: .seconds(5))
        #expect(await Self.ask(client, fixture) == nil)
        old.stop()
        let rvd = try HostLineRVD(fixture)
        defer { rvd.listener.stop() }
        try await Task.sleep(for: .milliseconds(1_100))
        let forgotten = CreatedActionApproval(approvalID: UUID(), continuationID: UUID(), subject: fixture.subject)
        #expect(await offPool { client.approvalStatus(forgotten) } == .unknown)
        #expect(await Self.ask(client, fixture) != nil)
    }

    // MARK: Who may ask

    /// Another program of the same user is no workspace host.
    @Test func onlyRVsOwnHostMayOpenALine() async throws {
        let fixture = try HostLineFixture()
        defer { fixture.remove() }
        let rvd = try HostLineRVD(fixture, trustsHost: false)
        defer { rvd.listener.stop() }
        let client = try fixture.client()
        #expect(await Self.ask(client, fixture) == nil)
        #expect(try await rvd.call(ListBoxAsksCall(), at: fixture.socket)?.asks.isEmpty == true)
    }

    @Test func anAgentThatEndedCanNeitherAskNorBeApproved() async throws {
        let fixture = try HostLineFixture()
        defer { fixture.remove() }
        let rvd = try HostLineRVD(fixture)
        defer { rvd.listener.stop() }
        let client = try fixture.client()
        let approval = try #require(await Self.ask(client, fixture))
        let shown = try #require(await rvd.call(ListBoxAsksCall(), at: fixture.socket)?.asks.first)
        #expect(fixture.registry.finishRuntime(fixture.instance.runtimeSessionID, reason: .runtimeEnded) == .revoked)
        #expect(try await rvd.call(Self.decision(shown, .approve), at: fixture.socket)?.outcome == .notWaiting)
        #expect(await offPool { client.approvalStatus(approval) } == nil)
        #expect(await Self.ask(client, fixture) == nil)
        // The cancel a host sends when it gives up still names the ask.
        await offPool { client.cancelApproval(approval) }
        #expect(try await rvd.call(ListBoxAsksCall(), at: fixture.socket)?.asks.isEmpty == true)
    }

    /// The host is gone: nobody is left to send the request.
    @Test func noAskOutlivesItsHost() async throws {
        let fixture = try HostLineFixture()
        defer { fixture.remove() }
        let rvd = try HostLineRVD(fixture)
        defer { rvd.listener.stop() }
        let reference = try #require(fixture.authority.reference(forRuntime: fixture.instance.runtimeSessionID))
        let host = try RawHost(fixture)
        #expect(try host.create(reference, authority: fixture.authority))
        #expect(try await rvd.call(ListBoxAsksCall(), at: fixture.socket)?.asks.count == 1)
        host.close()
        for _ in 0 ..< 50 where await rvd.approvals.listActionReviews().items.isEmpty == false {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(await rvd.approvals.listActionReviews().items.isEmpty)
    }

    // MARK: The line itself

    /// Too large to send is a no for that request, and only for that one.
    @Test func aRequestTooLargeForTheLineIsRefusedAlone() async throws {
        let fixture = try HostLineFixture()
        defer { fixture.remove() }
        let rvd = try HostLineRVD(fixture)
        defer { rvd.listener.stop() }
        let client = try fixture.client()
        let huge = HostLineFixture.request("/" + String(repeating: "x", count: FrameCodec.maxBodyBytes))
        #expect(await Self.ask(client, fixture, huge) == nil)
        #expect(await Self.ask(client, fixture) != nil)
    }

    /// Boxes keep their lines open for hours. Hooks have their own places.
    @Test func openLinesTakeNoneOfTheHooksPlaces() async throws {
        let fixture = try HostLineFixture()
        defer { fixture.remove() }
        let rvd = try HostLineRVD(fixture, limits: UnixConnectionLimits(maxConnections: 1, receiveTimeoutSeconds: 5))
        defer { rvd.listener.stop() }
        let client = try fixture.client()
        #expect(await Self.ask(client, fixture) != nil)
        #expect(try await rvd.call(ListBoxAsksCall(), at: fixture.socket)?.asks.count == 1)
        #expect(try await rvd.call(ListBoxAsksCall(), at: fixture.socket)?.asks.count == 1)
    }

    /// A box can ask from many requests at once, all on one line.
    @Test func manyAsksShareOneLine() async throws {
        let fixture = try HostLineFixture()
        defer { fixture.remove() }
        let rvd = try HostLineRVD(fixture)
        defer { rvd.listener.stop() }
        let client = try fixture.client()
        let ids = await withTaskGroup(of: UUID?.self) { group in
            for number in 0 ..< 8 {
                group.addTask { await Self.ask(client, fixture, HostLineFixture.request("/\(number)"))?.approvalID }
            }
            return await group.reduce(into: Set<UUID>()) { if let id = $1 { $0.insert(id) } }
        }
        #expect(ids.count == 8)
        let asks = try #require(await rvd.call(ListBoxAsksCall(), at: fixture.socket)).asks
        #expect(Set(asks.map(\.id)) == ids)
    }
}

/// Something at rvd's socket that does what a test says.
private final class FakeRVD: Sendable {
    private let listening: Int32
    private let path: String
    private let served = DispatchSemaphore(value: 0)

    init(_ fixture: HostLineFixture, _ serve: @escaping @Sendable (Int32) -> Void) throws {
        path = fixture.socket.path
        try FileManager.default.createDirectory(
            at: fixture.socket.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let socket = try UnixFrameIO.openStream()
        listening = socket
        var address = try UnixFrameIO.sockaddr(path: path)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: Glibc.sockaddr.self, capacity: 1) {
                Glibc.bind(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0 && Glibc.listen(socket, 8) == 0)
        let served = served
        let thread = Thread {
            while true {
                let client = accept(socket, nil, nil)
                guard client >= 0 else { return }
                serve(client)
                Glibc.close(client)
                served.signal()
            }
        }
        thread.start()
    }

    func waitUntilServed() { served.wait() }

    func stop() {
        shutdown(listening, Int32(SHUT_RDWR))
        Glibc.close(listening)
        unlink(path)
    }

    /// Says hello and opens a line, as rvd does.
    static func open(_ socket: Int32) -> Bool {
        do {
            _ = try UnixFrameIO.readFrame(fd: socket)
            let welcome = HelloAck(serviceSemver: ProtocolVersion.serviceSemver, status: .ok)
            try UnixFrameIO.writeFrame(fd: socket, body: IPCJSON.encode(welcome))
            guard HostLineOpening.read(try UnixFrameIO.readFrame(fd: socket)) != nil else { return false }
            try UnixFrameIO.writeFrame(fd: socket, body: IPCJSON.encode(HostLineMessage(id: 0, body: .opened)))
            return true
        } catch {
            return false
        }
    }
}

/// A workspace host that can vanish: its end of the line by hand.
private final class RawHost {
    private let socket: Int32

    init(_ fixture: HostLineFixture) throws {
        socket = try UnixFrameIO.openStream()
        var address = try UnixFrameIO.sockaddr(path: fixture.socket.path)
        let socket = socket
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: Glibc.sockaddr.self, capacity: 1) {
                Glibc.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(connected == 0)
        try UnixFrameIO.writeFrame(fd: socket, body: IPCJSON.encode(Hello()))
        _ = try UnixFrameIO.readFrame(fd: socket)
        try UnixFrameIO.writeFrame(fd: socket, body: IPCJSON.encode(HostLineOpening(registration: HostBridgeRegistration(
            workspace: fixture.authority.workspace.rawValue, host: fixture.authority.host.rawValue,
            generation: fixture.authority.generation.rawValue))))
        try #require(try read().body == .opened)
    }

    private func read() throws -> HostLineMessage {
        try IPCJSON.decode(HostLineMessage.self, from: UnixFrameIO.readFrame(fd: socket))
    }

    /// Files one ask, answering rvd's questions about the agent meanwhile.
    func create(_ reference: AgentPrincipalReference, authority: WorkspacePrincipalAuthority) throws -> Bool {
        let ask = HostActionApprovalCreateDTO(
            reference: reference, action: HostLineFixture.request(), reason: .reviewAsk, policyContext: "secret",
            definitionID: AgentDefinitionID(unchecked: "line-agent"),
            definitionRevision: AgentDefinitionRevision(digestHex: String(repeating: "d", count: 64)))
        try UnixFrameIO.writeFrame(fd: socket, body: IPCJSON.encode(HostLineMessage(id: 1, body: .create(ask))))
        while true {
            let message = try read()
            switch message.body {
            case .isActive(let asked):
                try UnixFrameIO.writeFrame(
                    fd: socket, body: IPCJSON.encode(HostLineMessage(id: message.id, body: .active(authority.resolve(asked)))))
            case .created: return true
            default: return false
            }
        }
    }

    func close() { Glibc.close(socket) }
}
#endif
