import Foundation
import RVDomain
import RVPolicy
import Testing
@testable import RVEgress
@testable import RVIsolation
@testable import RVSecrets

/// Plan piece 4.4: a box runtime launched without an operator definition
/// carries the box runtime identity, so its asks reach the approval surface
/// (the supervisor wiring itself is macOS-only; see
/// ProductionIdentityLaunchTests.legacyLaunchCarriesTheBoxRuntimeIdentityOnly).
@Suite("Box runtime identity")
struct BoxRuntimeIdentityTests {
    @Test func itNamesWithoutGranting() {
        let claude = BoxRuntimeIdentity.definition(host: .claude)
        #expect(claude.id.rawValue == AgentDefinitionStore.reservedBoxRuntimeID)
        #expect(claude.authorityCeiling == .none)
        #expect(claude.credentialBindings.isEmpty)
        #expect(claude.requiredAssurance == .unattested)
        #expect(claude.hookHost == .claude)
        #expect(claude.displayName == "claude in the box")
        // The integration is part of the revision.
        let codex = BoxRuntimeIdentity.definition(host: .codex)
        #expect(AgentDefinitionRevision.resolve(claude) != AgentDefinitionRevision.resolve(codex))
        #expect(BoxRuntimeIdentity.definition(host: nil).hookHost == nil)
        #expect(AgentDefinitionID(validating: AgentDefinitionStore.reservedBoxRuntimeID) != nil)
    }

    /// The host's second fence closes permit-launched runtimes to the CLI;
    /// a box runtime's identity must not trip it.
    @Test func theBoxIdentityIsNotAPermit() {
        func instance(_ definition: AgentDefinition) -> AgentInstance {
            AgentInstance(
                id: AgentInstanceID(), owner: OwnerPrincipal(uid: 501), definitionID: definition.id,
                definitionRevision: AgentDefinitionRevision.resolve(definition),
                workspaceSessionID: WorkspaceSessionID(), runtimeSessionID: RuntimeSessionID(),
                executableEvidence: .none, assurance: .launchObserved, groupLeader: RuntimeChildIdentity(pid: 100),
                workloadProcess: nil, parent: nil, effectiveAuthority: .none, delegableAuthority: .none, mintedAt: Date())
        }
        #expect(instance(BoxRuntimeIdentity.definition(host: .claude)).cameThroughPermit == false)
        let named = AgentDefinition(
            id: AgentDefinitionID(unchecked: "claude"), displayName: "Claude", blurb: "",
            executableRequirement: ExecutableRequirement(allowsUnsigned: true), hookHost: .claude, agentTag: "claude",
            resourceProfile: RuntimeResourceProfile(id: "p", projects: []), credentialBindings: [],
            requiredAssurance: .launchObserved, authorityCeiling: .none)
        #expect(instance(named).cameThroughPermit)
    }

    /// Without an identity an upload ask has no one to belong to; with the
    /// box identity bound the same ask is filed with the approval service.
    @Test func boundToARuntimeItsAsksReachTheApprovalSurface() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-boxid-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try #require(WorkingDirectory(validating: root.path))
        let runtime = RuntimeSession(
            id: RuntimeSessionID(), workspaceSessionID: WorkspaceSessionID(), host: .codex, workspace: workspace,
            backend: .microvm, startedAt: Date(), child: nil)
        let backend = FakeAskBackend()
        backend.authorizeAll()
        let session = RuntimeAdmissionSession(
            binding: RuntimeChannelBinding(session: runtime, capability: RuntimeCapability()),
            configuration: RuntimeAdmissionConfiguration(
                normalize: ParkHarness.normalize, executor: .effect(ParkEffect().run), approval: { _, _ in nil },
                policy: { _ in .empty }, evidence: RuntimeAdmissionEvidence(), askBackend: backend),
            launch: AdmittedLaunchContext(
                plan: compileContainedPlan(workspace: workspace), profileSource: "", workspacePath: workspace.rawValue),
            requestRead: -1, responseWrite: -1)
        defer { session.finish() }
        let approver = try #require(session.secretRequestApprover())
        let meter = ProjectUploadMeter(threshold: 10, timing: GatewayApprovalTiming(wait: 0.1, poll: 0.01, maximumWaiting: 1), log: { _ in })
        #expect(approver.subject()?.agent == nil)
        #expect(meter.admit(host: "paste.example", bytes: 100, approver: approver) == false)
        #expect(backend.snapshot.creates.isEmpty, "no principal: nothing can be filed")

        // What the supervisor does for every box runtime, cage or micro-VM.
        let definition = BoxRuntimeIdentity.definition(host: runtime.host)
        let registry = AgentInstanceRegistry(journal: .file(root.appendingPathComponent("instances.jsonl")))
        let instance = AgentInstance(
            id: AgentInstanceID(), owner: OwnerPrincipal(uid: 501), definitionID: definition.id,
            definitionRevision: AgentDefinitionRevision.resolve(definition),
            workspaceSessionID: runtime.workspaceSessionID, runtimeSessionID: runtime.id,
            executableEvidence: .none, assurance: .launchObserved, groupLeader: RuntimeChildIdentity(pid: 100),
            workloadProcess: nil, parent: nil, effectiveAuthority: definition.authorityCeiling,
            delegableAuthority: definition.authorityCeiling, mintedAt: Date())
        #expect(registry.announce(instance))
        #expect(session.bindAgentInstance(instance.id, registry: registry))
        let established = try #require(EstablishedRuntimeSession(session: runtime, instance: instance, establishedAt: Date()))
        #expect(registry.activate(established) != nil)
        #expect(approver.subject()?.agent?.isUsable == true)
        #expect(meter.admit(host: "paste.example", bytes: 1, approver: approver))
        #expect(backend.snapshot.creates.count == 1)

        // Authority dies with the runtime: asks stop having someone to belong to.
        _ = registry.finishRuntime(runtime.id, reason: .runtimeEnded)
        #expect(approver.subject()?.agent?.isUsable != true)
    }
}
