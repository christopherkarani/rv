import Foundation
import RVDomain
import RVEgress
import RVSecrets

/// One contained runtime launch, decided. `WorkspaceSessionSupervisor`
/// builds it, and every step down to `posix_spawn` reads it.
///
/// Facts that only make sense together sit in one case: a deadline exists
/// only behind Seatbelt, a frozen environment only on a retained launch,
/// and only a direct launch can read the Keychain.
struct LaunchSpec: Sendable {
    enum Wall: Sendable, Equatable {
        /// `limits` carry the deadline. `rv-pty-claim` applies them.
        case seatbelt(SealedSeatbeltProfile, limits: CageProcessLimits)
        /// A VM is sized by its own options and has no deadline.
        case microVM(MicroVMProfile)
        /// The lighter box. rv sets `limits` before the helper starts, and
        /// the watch keeps the deadline.
        case agentCage(AgentCageProfile, limits: CageProcessLimits)
    }

    /// Where the launch was decided, and so what is checked again at spawn.
    enum Provenance: Sendable {
        /// Resolved from live host state for this launch.
        case direct(KeychainReader)
        /// A prepared record. It must still be usable `at` this time.
        case prepared(RetainedLaunch, at: Date)
        /// A record one authorization was spent on. It must still be
        /// accepted, and the workspace must still be the retained folder.
        case accepted(RetainedLaunch, cwd: CwdCommitVerification)
    }

    let request: IsolatedLaunchRequest
    let wall: Wall
    let provenance: Provenance
    /// Selects credentials. The only field that does (step 8, F2).
    let stagingAgent: DefinitionStagingTag?
    /// Names the caller in records. Never selects credentials.
    let routedBy: HookHost?
    /// The principal this runtime's asks belong to.
    let agentDefinition: AgentDefinition?

    /// `timeoutSeconds` is what the caller asked for; `limits` hold the
    /// owner's ceiling. A micro-VM refuses a requested deadline, because
    /// nothing outside this host would enforce it.
    init(
        request: IsolatedLaunchRequest,
        provenance: Provenance,
        limits: CageProcessLimits,
        timeoutSeconds: UInt64? = nil,
        stagingAgent: DefinitionStagingTag? = nil,
        routedBy: HookHost? = nil,
        agentDefinition: AgentDefinition? = nil
    ) throws(IsolationApplyError) {
        switch request.launch {
        case .seatbelt(let profile):
            wall = .seatbelt(profile, limits: limits.withRequestedTimeout(timeoutSeconds))
        case .microvm(let profile):
            guard timeoutSeconds == nil else { throw .backendMismatch }
            wall = .microVM(profile)
        case .agentCage(let profile):
            wall = .agentCage(profile, limits: limits.withRequestedTimeout(timeoutSeconds))
        case .landlock, .unsandboxed:
            throw .containedGuaranteesUnsupported
        }
        self.request = request
        self.provenance = provenance
        self.stagingAgent = stagingAgent
        self.routedBy = routedBy
        self.agentDefinition = agentDefinition
    }

    /// Canonical workspace the wall was built for.
    var workspacePath: String {
        switch wall {
        case .seatbelt(let profile, _): profile.workspacePath
        case .microVM(let profile): profile.workspacePath
        case .agentCage(let profile, _): profile.workspacePath
        }
    }

    var backend: RuntimeIsolationBackend {
        switch wall {
        case .seatbelt: .seatbelt
        case .microVM: .microvm
        case .agentCage: .landlock
        }
    }

    var microVMProfile: MicroVMProfile? {
        switch wall {
        case .seatbelt, .agentCage: nil
        case .microVM(let profile): profile
        }
    }

    var seatbeltProfile: SealedSeatbeltProfile? {
        switch wall {
        case .seatbelt(let profile, _): profile
        case .microVM, .agentCage: nil
        }
    }

    /// Caps for this runtime's leader, and for the one-shots it asks for.
    var limits: CageProcessLimits {
        switch wall {
        case .seatbelt(_, let limits), .agentCage(_, let limits): limits
        case .microVM: .standard
        }
    }

    /// A retained launch stages no secret, whatever its record says.
    var keychainReader: KeychainReader {
        switch provenance {
        case .direct(let reader): reader
        case .prepared, .accepted: .denied
        }
    }

    var retained: RetainedLaunch? {
        switch provenance {
        case .direct: nil
        case .prepared(let retained, _), .accepted(let retained, _): retained
        }
    }

    var cwdVerification: CwdCommitVerification? {
        switch provenance {
        case .direct, .prepared: nil
        case .accepted(_, let cwd): cwd
        }
    }
}

/// What a launch takes from its prepared record.
struct RetainedLaunch: Sendable, Equatable {
    let id: PreparedLaunchID
    /// The cage environment preparation froze. A micro-VM builds its own.
    let environment: [String]
    let executable: ExecutableCommitVerification?
}

/// Cwd re-verification for the spawn-commit critical section: the live
/// policy workspace must still resolve to the retained identity.
struct CwdCommitVerification: Sendable, Equatable {
    let policyWorkspacePath: String
    let expected: CwdIdentityStamp
}

/// Executable re-verification for the spawn-commit critical section:
/// the custom executable's live bytes must still hash to the digest
/// the operator authorized. Nil for named selections (weak-only, no
/// pinned digest to verify).
struct ExecutableCommitVerification: Sendable, Equatable {
    let executablePath: String
    let expectedSHA256: String
    /// Dispatch-captured regular-file size. Nil when dispatch could not
    /// measure one (missing or non-regular executable): verification
    /// then always refuses. Bounds the commit hash so a swapped-in huge
    /// file refuses after a stat instead of stalling the supervisor
    /// state lock hashing to EOF.
    let expectedByteCount: UInt64?
}

/// Where a launch is recorded, who answers its asks, and how it is tracked.
struct LaunchContext: Sendable {
    enum Tracking: Sendable, Equatable {
        /// Listed in the workspace, refused past `limit` running runtimes.
        case listed(limit: Int?)
        /// The caller watches it and closes the workspace after it.
        case callerWatched
    }

    let sessionStore: RuntimeSessionStore
    let admission: RuntimeAdmissionConfiguration
    let tracking: Tracking
}

/// What one runtime alone receives, minted just before its spawn.
struct LaunchBindings: Sendable {
    /// Nil when the proxy did not bind: no proxy variables are set.
    let egressPort: Int?
    /// Rides the proxy URL (PAT-2-5); without it the proxy answers 407.
    let egressCredential: EgressProxyCredential
    /// Nil without placeholders: nothing is relayed into a VM.
    let gatewayPort: Int?
    let keychain: [(name: String, value: String)]
    /// Where this workspace's session keeps rv's files; nil in the usual place.
    var configuration: URL?
    /// Runs in place of the wall's helper; only a test names one.
    var helper: String?
}
