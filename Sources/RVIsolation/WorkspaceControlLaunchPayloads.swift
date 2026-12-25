import Foundation
import RVDomain

// Launch-family validation layer: parses the codec's per-op payloads
// into validated launch values. Each payload is constructible only
// valid, and every refusal code matches the legacy per-op guards
// exactly.

/// Validated `launchRuntime` fields: an absolute command, resolved IO, an
/// optional hook participant, the resolved resource profile (nil selects
/// the base fence), and an optional micro-VM or agent cage (neither selects
/// Seatbelt).
struct LaunchRuntimePayload: Sendable, Equatable {
    var command: IsolatedCommand
    var io: IsolatedIO
    var hook: HookHost?
    var resourceProfile: RuntimeResourceProfile?
    var microVM: MicroVMLaunchOptions? = nil
    var agentCage = false
    var timeoutSeconds: UInt64? = nil

    /// Ordered exactly like the legacy handler: executable, profile, hook,
    /// command, IO. The profile lookup precedes hook/command/IO selection,
    /// so a doubly-faulty message reports resourceProfileUnavailable.
    /// As `parse`, but a profile ID the host's copy of the policy doesn't
    /// know is looked up once more in the owner's current policy, read
    /// through the same checked loader: a profile `rv codex` wrote after
    /// the host started (the box `rv claude` opened). Nothing else widens:
    /// an ID still unknown refuses as before.
    static func parse(
        _ fields: WorkspaceControlRequestPayload.Launch,
        resourcePolicy: RuntimeResourcePolicy,
        reloading reload: (@Sendable () -> RuntimeResourcePolicy?)?,
        project: String
    ) throws(WorkspaceControlCode) -> LaunchRuntimePayload {
        do {
            return try parse(fields, resourcePolicy: resourcePolicy, project: project)
        } catch {
            guard error == .resourceProfileUnavailable, fields.resourceProfileID != nil, let reloaded = reload?()
            else { throw error }
            return try parse(fields, resourcePolicy: reloaded, project: project)
        }
    }

    static func parse(
        _ fields: WorkspaceControlRequestPayload.Launch,
        resourcePolicy: RuntimeResourcePolicy,
        project: String
    ) throws(WorkspaceControlCode) -> LaunchRuntimePayload {
        guard let executable = fields.executable, executable.hasPrefix("/"),
            fields.agentCage != true || fields.microvm == nil
        else {
            throw .invalidRequest
        }
        // Explicit selection only: a missing ID always means the base fence.
        // The policy's defaultProfile is a UI hint the host never consults.
        let resourceProfile: RuntimeResourceProfile?
        if let id = fields.resourceProfileID {
            guard let selected = resourcePolicy.profile(id: id, project: project) else {
                throw .resourceProfileUnavailable
            }
            resourceProfile = selected
        } else {
            resourceProfile = nil
        }
        let hook = try legacyLaunchHookSelection(fields.hook)
        guard let command = IsolatedCommand(
            executable: executable,
            arguments: fields.arguments ?? []
        ) else {
            throw .invalidRequest
        }
        return LaunchRuntimePayload(
            command: command,
            io: try workspaceLaunchIO(io: fields.io, rows: fields.rows, columns: fields.columns),
            hook: hook,
            resourceProfile: resourceProfile,
            microVM: fields.microvm,
            agentCage: fields.agentCage == true,
            timeoutSeconds: fields.timeoutSeconds
        )
    }
}

/// Validated `ensureTerminalRuntime` fields: a launch that must carry a PTY.
/// The profile ID stays raw: the existing-runtime shortcut is
/// profile-agnostic and creation re-adjudicates through the launch path.
struct EnsureTerminalRuntimePayload: Sendable, Equatable {
    var command: IsolatedCommand
    var io: IsolatedIO
    var hook: HookHost?
    var resourceProfileID: String?

    /// Structural parse only (no policy lookup). Mirrors the legacy single
    /// guard: absolute command, well-formed hook, terminal IO.
    static func parse(
        _ fields: WorkspaceControlRequestPayload.Launch
    ) throws(WorkspaceControlCode) -> EnsureTerminalRuntimePayload {
        // The reuse shortcut is backend-agnostic; a launch in a micro-VM or
        // the agent cage must not silently attach to (or start) a Seatbelt
        // runtime. A reused runtime keeps its own deadline, so a new one is
        // refused too.
        guard fields.microvm == nil, fields.agentCage != true, fields.timeoutSeconds == nil,
            let executable = fields.executable, executable.hasPrefix("/"),
            let command = IsolatedCommand(
                executable: executable,
                arguments: fields.arguments ?? []
            )
        else {
            throw .invalidRequest
        }
        let hook = try legacyLaunchHookSelection(fields.hook)
        let io = try workspaceLaunchIO(io: fields.io, rows: fields.rows, columns: fields.columns)
        guard case .pseudoTerminal = io else { throw .invalidRequest }
        return EnsureTerminalRuntimePayload(
            command: command, io: io, hook: hook, resourceProfileID: fields.resourceProfileID)
    }
}

/// Validated `cancelRuntime` fields: the runtime to cancel.
struct CancelRuntimePayload: Sendable, Equatable {
    var runtime: UUID

    static func parse(
        _ fields: WorkspaceControlRequestPayload.RuntimeRef
    ) throws(WorkspaceControlCode) -> CancelRuntimePayload {
        guard let runtime = fields.runtime else {
            throw .invalidRequest
        }
        return CancelRuntimePayload(runtime: runtime)
    }
}

/// Maps the legacy launch wire's hook field to protocol participation.
///
/// Step 8 (F2): a well-formed tag that names a `HookHost` selects hook
/// protocol handling; any other well-formed tag is accepted but selects
/// nothing. Malformed tags are refused. The result feeds hook protocol
/// only — staging selection is definition-derived (`launchLegacy` takes
/// no tag), so no wire value can select credentials.
func legacyLaunchHookSelection(_ raw: String?) throws(WorkspaceControlCode) -> HookHost? {
    guard let raw else { return nil }
    guard AgentTagValidator.isValid(raw) else { throw .invalidRequest }
    return HookHost(rawValue: raw)
}
