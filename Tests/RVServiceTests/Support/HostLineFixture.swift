#if os(Linux)
import Foundation
import Glibc
import RVDomain
import RVIPC
import RVPolicy
import Testing
@testable import RVIsolation
@testable import RVService

/// A box's side of a line to rvd: one running agent, the host's own records
/// of it, and a client that may ask in its name. This process plays rvd's
/// program or the workspace host's, whichever name `folder` gives it.
struct HostLineFixture {
    let root: URL
    let registry: AgentInstanceRegistry
    let authority: WorkspacePrincipalAuthority
    let instance: AgentInstance
    let subject: RuntimeAdmissionSubject
    var socket: URL { root.appendingPathComponent("rv/rvd.sock") }

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-line-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        registry = AgentInstanceRegistry(journal: .file(root.appendingPathComponent("instances.jsonl")))
        let workspace = WorkspaceSessionID()
        let runtime = RuntimeSessionID()
        let place = try #require(WorkingDirectory(validating: root.path))
        let agent = AgentDefinition(
            id: AgentDefinitionID(unchecked: "line-agent"), displayName: "Line agent", blurb: "",
            executableRequirement: ExecutableRequirement(allowsUnsigned: true), hookHost: .claude,
            agentTag: "line-agent", resourceProfile: RuntimeResourceProfile(id: "line-agent", projects: []),
            credentialBindings: [], requiredAssurance: .launchObserved, authorityCeiling: AgentAuthority(scopes: []))
        instance = AgentInstance(
            id: AgentInstanceID(), owner: OwnerPrincipal(uid: getuid()), definitionID: agent.id,
            definitionRevision: AgentDefinitionRevision.resolve(agent), workspaceSessionID: workspace,
            runtimeSessionID: runtime, executableEvidence: .none, assurance: .launchObserved,
            groupLeader: RuntimeChildIdentity(pid: 4242), workloadProcess: nil, parent: nil,
            effectiveAuthority: agent.authorityCeiling, delegableAuthority: agent.authorityCeiling,
            mintedAt: Date(timeIntervalSince1970: 0))
        let session = RuntimeSession(
            id: runtime, workspaceSessionID: workspace, host: .claude, workspace: place, backend: .microvm,
            startedAt: Date(), child: nil)
        #expect(registry.announce(instance))
        let established = try #require(EstablishedRuntimeSession(
            session: session, instance: instance, establishedAt: Date()))
        _ = try #require(registry.activate(established))
        authority = WorkspacePrincipalAuthority(registry: registry, workspace: workspace, host: WorkspaceHostID())
        subject = RuntimeAdmissionSubject(
            session: session, policyWorkspace: place,
            agent: AuthenticatedAgentContext(instance: instance, validity: .active))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    /// A folder where this test program is installed as `name`.
    func programs(_ name: String) throws -> LinuxPeerIdentity {
        let folder = root.appendingPathComponent("programs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let itself = try FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe")
        try FileManager.default.createSymbolicLink(atPath: folder.path + "/" + name, withDestinationPath: itself)
        return LinuxPeerIdentity(folder: folder.path)
    }

    /// The limits are long: this process answers itself, from a pool that
    /// every other test uses at the same time. `trustsRVD` false: the
    /// program at the socket is not the one installed as rvd.
    func client(
        limit: DispatchTimeInterval = .seconds(60), secondsToOpen: Int = 60, trustsRVD: Bool = true, path: String? = nil
    ) throws -> HostLineClient {
        let path = path ?? socket.path
        let client = HostLineClient(
            socketPath: { path }, programs: try programs(trustsRVD ? "rvd" : "rv-cli"), limit: limit,
            secondsToOpen: secondsToOpen)
        client.serve(authority)
        return client
    }

    static func request(
        _ path: String = "/acme/api.git/git-receive-pack", summary: String? = "push to main in acme/api",
        secret: String = "GITHUB_TOKEN"
    ) -> ProposedAction {
        .secretRequest(SecretRequestAction(
            secret: secret, method: "POST", host: "github.com", path: path,
            targetSHA256: String(repeating: "a", count: 64), bodySHA256: String(repeating: "b", count: 64), bodyBytes: 1_234,
            headersSHA256: String(repeating: "c", count: 64),
            operationHeaders: [.init(name: "content-type", value: "application/x-git-receive-pack-request")]
                + (summary.map { [.init(name: SecretRequestAction.edgeHeader, value: $0)] } ?? [])))
    }
}

/// rvd on a socket of its own, with the owner's password known.
struct HostLineRVD {
    static let password = "the owner's"

    struct Checker: OwnerPasswordChecking {
        func check(_ password: String) async -> Bool? { password == HostLineRVD.password }
    }

    let approvals: ActionApprovalCeremonyService
    let runtime: ServiceRuntime
    let listener: UnixEvaluateListener

    init(_ fixture: HostLineFixture, trustsHost: Bool = true, limits: UnixConnectionLimits = .standard) throws {
        let hosts = LiveWorkspaceHostRegistry()
        approvals = ActionApprovalCeremonyService(hosts: hosts)
        runtime = ServiceRuntime(
            snapshots: nil, catalog: nil, home: HomeDirectory(validating: try isolatedHomeDirectory().path),
            allowOnce: nil, allowOnceDirectory: try isolatedAllowOnceDirectory(),
            idleExitSeconds: IdleWatchdog.defaultSeconds, log: nil, analytics: nil, clock: { Date() },
            pendingApprovals: .automatic, ceremonies: WorkspaceOperatorCeremonyService(), actionCeremonies: approvals,
            ownerPresence: OwnerPresence(checker: Checker()))
        listener = UnixEvaluateListener(
            runtime: runtime, watchdog: IdleWatchdog(seconds: 300), socketURL: fixture.socket, limits: limits,
            hostLines: HostLineListener(
                hosts: hosts, approvals: approvals,
                programs: try fixture.programs(trustsHost ? "rv-workspace-host" : "rv-cli"), agentLimit: .seconds(60)))
        try listener.start()
    }

    /// One call as `rv` makes it: a fresh connection of the same user.
    func call<C: IPCCall & Sendable>(_ call: C, at socket: URL) async throws -> C.Reply? {
        let response = try await offPool {
            let client = UnixEvaluateClient(path: socket.path)
            try client.connect()
            defer { client.close() }
            _ = try client.send(body: IPCJSON.encode(Hello()))
            return try IPCJSON.decode(
                IPCResponse.self, from: client.send(body: IPCJSON.encode(IPCRequest(method: call.method))))
        }
        return C.extract(response.result)
    }
}
#endif
