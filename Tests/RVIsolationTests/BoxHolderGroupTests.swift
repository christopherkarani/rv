#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Synchronization
import Testing
@testable import RVIsolation
@testable import RVIsolationCore
@testable import RVSecrets

/// A box seat that joins an open box reaches the gateway through the
/// box's holder, which is not in the joining launch's runtime. The lease
/// takes the holder as a second home, and only a holder running rv's own
/// `rv-microvm`.
@Suite("Box holder group")
struct BoxHolderGroupTests {
    private let holder = ProcessGroupFact(pgid: ValidatedPGID(6161)!, startSeconds: 9, startMicroseconds: 8)

    private func entry(group: ProcessGroupFact?) throws -> SecretGateway.Entry {
        SecretGateway.Entry(
            secret: "OPENAI_API_KEY", prefix: "sk-", value: try #require(SecretValue("sk-live-REAL-0123456789")),
            upstream: try #require(URL(string: "https://api.example.com/v1")), fingerprint: "abcd", runtime: "R2",
            surfaces: [.header], processGroup: group)
    }

    private func request(_ placeholder: SecretPlaceholder) -> String {
        "GET /s/OPENAI_API_KEY/models HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n\r\n"
    }

    @Test func aJoinedSeatSpendsThroughTheBoxHolder() throws {
        let upstream = RecordingUpstream(status: 200)
        let audit = AuditRecords()
        let holder = holder
        let checks = PeerChecks { $0 == holder ? .member : .outsider }
        let gateway = SecretGateway(transport: upstream.transport, peers: checks.check, audit: audit.record)
        let port = try gateway.start().get()
        defer { gateway.stop() }
        let placeholder = SecretPlaceholder.mint(prefix: "sk-")
        gateway.register(placeholder, entry: try entry(group: testProcessGroup))

        #expect(try gatewayExchange(port: port, request(placeholder)).status == 403)
        #expect(audit.items.withLock { $0.last?.refusal?.code } == "runtimeMismatch")

        gateway.bind([placeholder], boxHolder: holder)
        #expect(try gatewayExchange(port: port, request(placeholder)).status == 200)
        #expect(upstream.requests.count == 1)
        // The runtime's own group is asked first, then the holder.
        let asked = checks.seen.withLock { $0.suffix(2).map(\.group) }
        #expect(asked == [testProcessGroup, holder])
    }

    @Test func aPeerInNeitherHomeIsStillRefused() throws {
        let upstream = RecordingUpstream(status: 200)
        let audit = AuditRecords()
        let gateway = SecretGateway(transport: upstream.transport, peers: .fixed(.outsider), audit: audit.record)
        let port = try gateway.start().get()
        defer { gateway.stop() }
        let placeholder = SecretPlaceholder.mint(prefix: "sk-")
        gateway.register(placeholder, entry: try entry(group: testProcessGroup))
        gateway.bind([placeholder], boxHolder: holder)

        #expect(try gatewayExchange(port: port, request(placeholder)).status == 403)
        #expect(upstream.requests.isEmpty)
        #expect(audit.items.withLock { $0.last?.refusal?.code } == "runtimeMismatch")
    }

    @Test func aHolderAloneDoesNotStandInForAnUnboundRuntime() throws {
        let upstream = RecordingUpstream(status: 200)
        let audit = AuditRecords()
        let gateway = SecretGateway(transport: upstream.transport, peers: .fixed(.member), audit: audit.record)
        let port = try gateway.start().get()
        defer { gateway.stop() }
        let placeholder = SecretPlaceholder.mint(prefix: "sk-")
        gateway.register(placeholder, entry: try entry(group: nil))
        gateway.bind([placeholder], boxHolder: holder)

        #expect(try gatewayExchange(port: port, request(placeholder)).status == 403)
        #expect(audit.items.withLock { $0.last?.refusal?.code } == "runtimeUnverified")
    }

    @Test func homesAnswerUnverifiableOnlyWhenNoGroupClaimsThePeer() {
        let peer = GatewayPeer(port: 50_000, gatewayPort: 40_000)
        let holder = holder
        var unreadable = GatewayPeerHomes(
            peer: peer, check: GatewayPeerCheck { _, group in group == holder ? .unverifiable : .outsider })
        #expect(unreadable.home(among: [testProcessGroup, holder]).verdict == .unverifiable)
        var found = GatewayPeerHomes(
            peer: peer, check: GatewayPeerCheck { _, group in group == holder ? .member : .unverifiable })
        let home = found.home(among: [testProcessGroup, holder])
        #expect(home.verdict == .member && home.group == holder)
        var none = GatewayPeerHomes(peer: peer, check: .fixed(.member))
        #expect(none.home(among: []).verdict == .unverifiable)
    }

    // MARK: - Which holder counts

    final class HolderTable: ProcessTable {
        var identity: ProcessIdentity?
        var running: ProcessExecutable?
        let failedListingIsEmptySession = false

        init(identity: ProcessIdentity?, running: ProcessExecutable?) {
            self.identity = identity
            self.running = running
        }

        func lookup(_ pid: pid_t) -> ProcessLookup { identity.map(ProcessLookup.found) ?? .absent }
        func session(of pid: pid_t) -> pid_t? { nil }
        func children(of pid: pid_t) -> [pid_t]? { [] }
        func userProcesses() -> [pid_t]? { [] }
        func holdsSocket(_ pid: pid_t, _ peer: GatewayPeer) -> Bool? { nil }
        func executable(_ pid: pid_t) -> ProcessExecutable? { running }
    }

    private func helperFile() throws -> (directory: URL, helper: String) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-holder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let helper = directory.appendingPathComponent("rv-microvm").path
        #expect(FileManager.default.createFile(atPath: helper, contents: Data("bin".utf8)))
        return (directory, helper)
    }

    @Test func theHolderCountsWhileItLeadsItsGroupAndRunsRvsHelper() throws {
        let (directory, helper) = try helperFile()
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = directory.appendingPathComponent("linked-microvm").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: helper)
        let leader = ProcessIdentity(pid: 6161, parent: 1, group: 6161, startSeconds: 9, startMicroseconds: 8)

        let table = HolderTable(identity: leader, running: .path(helper))
        #expect(BoxHolderGroup.group(holder: 6161, helper: helper, in: table) == holder)
        // The helper named through a link is the same file.
        #expect(BoxHolderGroup.group(holder: 6161, helper: link, in: table) == holder)
    }

    @Test func aHolderRunningAnotherBinaryOrInAnotherGroupDoesNotCount() throws {
        let (directory, helper) = try helperFile()
        defer { try? FileManager.default.removeItem(at: directory) }
        let other = directory.appendingPathComponent("node").path
        #expect(FileManager.default.createFile(atPath: other, contents: Data("js".utf8)))
        let leader = ProcessIdentity(pid: 6161, parent: 1, group: 6161, startSeconds: 9, startMicroseconds: 8)
        let joined = ProcessIdentity(pid: 6161, parent: 1, group: 7000, startSeconds: 9, startMicroseconds: 8)

        #expect(BoxHolderGroup.group(holder: 6161, helper: helper, in: HolderTable(identity: leader, running: .path(other))) == nil)
        #expect(BoxHolderGroup.group(holder: 6161, helper: helper, in: HolderTable(identity: leader, running: nil)) == nil)
        #expect(BoxHolderGroup.group(holder: 6161, helper: helper, in: HolderTable(identity: joined, running: .path(helper))) == nil)
        #expect(BoxHolderGroup.group(holder: 6161, helper: helper, in: HolderTable(identity: nil, running: .path(helper))) == nil)
        // A helper path that names nothing matches nothing.
        #expect(BoxHolderGroup.group(
            holder: 6161, helper: directory.appendingPathComponent("gone").path,
            in: HolderTable(identity: leader, running: .path(helper))) == nil)
    }
}
