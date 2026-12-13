import RVDomain
import RVPolicy

/// The agent identity every box runtime carries (plan piece 4.4), cage or
/// micro-VM, so an ask from the box (a gateway `approve` rule, an edge-rule
/// ask, the upload meter) has a principal to belong to and reaches the
/// normal approval surface instead of ending `approvalUnavailable`.
///
/// It names, it does not grant: the authority ceiling is empty, there are
/// no credential bindings, and the assurance is only what rv observed (it
/// spawned the process group). A box runtime launched without an operator
/// definition still launches exactly as before (the same cage profile, the
/// same micro-VM options); only the identity is new. The id is reserved
/// (`AgentDefinitionStore.reservedBoxRuntimeID`), so operator config can't
/// define a named agent that collides with it.
enum BoxRuntimeIdentity {
    /// The definition for a box runtime of `host` (nil: a runtime with no
    /// agent integration, such as a shell in the box). The integration is
    /// part of the revision, so Claude's and Codex's box identities differ.
    static func definition(host: HookHost?) -> AgentDefinition {
        let id = AgentDefinitionStore.reservedBoxRuntimeID
        let name = host.map { "\($0.rawValue) in the box" } ?? "Runtime in the box"
        return AgentDefinition(
            id: AgentDefinitionID(unchecked: id),
            displayName: name,
            blurb: "A box runtime rv launched. Names who asked; carries no authority and no credential grants.",
            executableRequirement: ExecutableRequirement(allowsUnsigned: true),
            hookHost: host,
            agentTag: host?.rawValue,
            resourceProfile: RuntimeResourceProfile(id: id, projects: []),
            credentialBindings: [],
            requiredAssurance: .unattested,
            authorityCeiling: .none
        )
    }
}

extension AgentInstance {
    /// Whether this instance came through the permit ceremony (an operator
    /// definition or an ad-hoc snapshot the owner reviewed), as opposed to
    /// the box runtime identity every launch-op runtime carries. The host's
    /// second fence closes only the former to the CLI.
    var cameThroughPermit: Bool {
        definitionID.rawValue != AgentDefinitionStore.reservedBoxRuntimeID
    }
}
