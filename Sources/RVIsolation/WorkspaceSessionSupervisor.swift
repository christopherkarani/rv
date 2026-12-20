#if os(macOS)
import Darwin
import Synchronization
#endif
import Foundation
import RVDomain
import RVPolicy

/// Why a workspace operation stopped.
///
/// Spawn, publish, and unmount failures stay `IsolationApplyError` values.
/// The other cases are workspace lifetime failures: the process was not
/// started, or close refused to publish because a child was still alive.
enum WorkspaceSessionError: Error, Sendable, Equatable {
    case apply(IsolationApplyError)
    /// Close has been accepted, or the workspace is not active. No process was spawned.
    case notAcceptingRuntime(WorkspaceLifecycle)
    /// A child process group was still alive. The workspace was not published.
    case childTeardownFailed
    case cleanupFailed(IsolationApplyError)
    /// Publish was refused or failed. The original directory is restored
    /// (see `reason`); the agent's volume was not discarded but kept as the
    /// detached disk image at `retainedImage`. `reason` is the operator
    /// summary of `WorkspacePublishOutcome`.
    case publishRejected(retainedImage: String, reason: String)
    case alreadyClosed
    case unknownRuntime(RuntimeSessionID)
    /// The workspace is active, and the concurrent running-runtime cap is full.
    /// No process was spawned.
    case runtimeLimit
    /// Another live RV process holds this project. No second workspace was created.
    case ownedByLiveProcess(UUID?)
    /// Recovery is already running for this project.
    case recoveryInProgress(UUID)
    /// The previous workspace cannot be reclaimed automatically.
    case unresolvedWorkspace(WorkspaceRecoveryBlock)
    /// Identity-launch preparation refused the proposal. No process was
    /// spawned and nothing was stored.
    case preparationFailed(PreparedLaunchError)
    /// No usable prepared launch for the presented reference: absent,
    /// expired, bound to another workspace, or the workspace is no longer
    /// active. Deliberately undifferentiated: callers must re-prepare, and
    /// no expiry oracle is exposed. No process was spawned.
    case unknownPreparedLaunch
    /// A concurrent redemption attempt already holds this prepared
    /// operation's single acceptance; the recorded outcome (once finished)
    /// belongs to that attempt. No second dispatch occurred.
    case redemptionAlreadyAccepted
}

enum WorkspaceSessionFailure {
    static func isolation(_ error: WorkspaceSessionError) -> IsolationApplyError {
        switch error {
        case .apply(let error), .cleanupFailed(let error):
            error
        case .childTeardownFailed:
            .lifetimeBoundaryFailed
        case .publishRejected:
            .workspaceInodeBoundaryFailed
        case .notAcceptingRuntime, .alreadyClosed, .unknownRuntime, .runtimeLimit:
            .workspaceInodeBoundaryFailed
        case .preparationFailed, .unknownPreparedLaunch, .redemptionAlreadyAccepted:
            // Preparation/dispatch never flow through the executor outcome
            // mapping; a refused proposal, stale prepared reference, or
            // duplicate redemption is a request-lifecycle failure, like an
            // unknown runtime.
            .workspaceInodeBoundaryFailed
        case .ownedByLiveProcess:
            .workspaceUnresolved("liveOwner")
        case .recoveryInProgress:
            .workspaceUnresolved("recoveryInProgress")
        case .unresolvedWorkspace(let block):
            .workspaceUnresolved(block.reason.rawValue)
        }
    }
}

/// A runtime that has passed the Seatbelt handshake and is still the
/// workspace's responsibility until it exits or the workspace closes.
struct RunningRuntime: Sendable {
    let session: RuntimeSession
    let capability: RuntimeCapability

    var id: RuntimeSessionID { session.id }
}

/// Identity of a descriptor RV still holds. A runtime must not have this
/// device and inode open.
struct WorkspaceControlFile: Equatable, Sendable {
    var device: UInt64
    var inode: UInt64
}

/// The one owner of a protected workspace.
///
/// The private volume, publish, and child registration are serialized on
/// this object's lock. Child waits run on the caller's thread for a
/// single-runtime launch, so Swift task cancellation is visible, and on an
/// owned thread for every additional runtime. Those threads are retained
/// until the process group is dead. There is no process-wide workspace table.
///
/// Only the workspace host process opens a supervisor. Interactive commands
/// in other processes attach through `WorkspaceClient`; they cannot name
/// this type.
// All supervisor-owned mutable state is in `Mutex<State>`; the inode
// boundary serializes its own fds and flags behind `BoundaryMutable`.
final class WorkspaceSessionSupervisor: Sendable {
    #if os(macOS)
    private struct State: Sendable {
        var close = WorkspaceCloseState()
        var children: [RuntimeSessionID: WorkspaceChild] = [:]
        var publishCount = 0
        var recordError: IsolationApplyError?
        var abandoned = false
        var reviewTask: Task<Void, Never>?
    }

    let id: WorkspaceSessionID
    private let original: WorkingDirectory
    private let protected: WorkingDirectory
    private let createdAt: Date
    private let boundary: WorkspaceInodeBoundary
    private let lifecycleLog: WorkspaceLifecycleStore
    private let ownerLock: WorkspaceOwnerLock
    /// Live Agent Instances this workspace host owns. A box runtime
    /// launched without an Agent Definition carries `BoxRuntimeIdentity`
    /// (plan piece 4.4) and otherwise keeps the legacy behavior.
    let agentInstances: AgentInstanceRegistry
    /// What this project's boxes upload to hosts rv hasn't seen (plan piece
    /// 4.5), shared by every runtime's egress proxy.
    let uploadMeter: ProjectUploadMeter
    /// The keys masked in this box copy (plan piece 5.3). Real values in
    /// memory only; the gateway swaps them back for cage runtimes.
    let boxCopyMask = Mutex(BoxCopySecretMask.Manifest())
    /// Ephemeral prepared identity launches. In-memory only; every entry
    /// is dropped when close is accepted. Preparation and closure nest
    /// store access inside the lifecycle lock (ordering: lifecycle, then
    /// store) so the two can neither deadlock nor resurrect entries.
    private let preparedLaunches = PreparedLaunchStore()
    private let state: Mutex<State>
    /// Test seam: observes each per-runtime egress proxy at construction
    /// (mirrors `redeemPreparedLaunch`'s `preAcceptHook`). Production leaves
    /// it nil; wiring tests use it to capture proxies that never register
    /// (retired children). Boxed: the spawn path reads it off the test thread.
    private let egressConstructionHookBox = Mutex<(@Sendable (EgressProxy) -> Void)?>(nil)
    /// Caps every runtime and admission one-shot of this workspace starts
    /// with. The host sets them from `runtime-resources.json` before it
    /// serves a launch; until then the defaults apply.
    private let processLimitsBox = Mutex(CageProcessLimits.standard)

    func configureProcessLimits(_ policy: RuntimeProcessLimits?) {
        processLimitsBox.withLock { $0 = CageProcessLimits(policy: policy) }
    }

    var processLimits: CageProcessLimits {
        processLimitsBox.withLock { $0 }
    }
    /// Phase 4 review queue: denial intake plus live approval loading.
    /// Nil when the review config directory is unavailable (fail closed:
    /// denials still log, static policy still stands, no live updates).
    let reviewQueue: NetworkReviewQueue?
    /// Test seam: replaces the production denial log in every per-runtime
    /// record closure, so wiring tests capture denials in memory instead of
    /// touching the real `~/.config`. Production leaves it nil.
    private let denialRecorder: (@Sendable (EgressProxyDenial) -> Void)?
    /// Leases profile `secrets` per launch; the gateway starts on first use.
    private let secretBroker: SecretLaunchBroker?
    /// rv's config directory: where the box VM leaves its tree to come home.
    let boxConfigDirectory: URL?

    private init(
        id: WorkspaceSessionID,
        original: WorkingDirectory,
        protected: WorkingDirectory,
        createdAt: Date,
        boundary: WorkspaceInodeBoundary,
        lifecycleLog: WorkspaceLifecycleStore,
        ownerLock: WorkspaceOwnerLock,
        instanceJournal: AgentInstanceJournalStore,
        secretBroker: SecretLaunchBroker?,
        reviewConfigDirectory: URL?,
        denialRecorder: (@Sendable (EgressProxyDenial) -> Void)? = nil
    ) {
        self.secretBroker = secretBroker ?? SecretLaunchBroker.production(workspace: id.rawValue.uuidString)
        self.uploadMeter = ProjectUploadMeter(log: ProjectUploadMeter.stderrAndAudit(workspace: id.rawValue.uuidString))
        self.id = id
        self.original = original
        self.protected = protected
        self.createdAt = createdAt
        self.boundary = boundary
        self.lifecycleLog = lifecycleLog
        self.ownerLock = ownerLock
        self.agentInstances = AgentInstanceRegistry(journal: instanceJournal)
        self.state = Mutex(State())
        // No shared CONNECT proxy: each runtime gets its own credentialed
        // instance at the spawn seam (REQ-2-1), so no open loopback proxy
        // survives as a cross-runtime authority (SEC-2-2, separation —
        // not cross-cage secrecy on the coarse profile; see
        // `egressProxyURL`). Policy denials
        // still feed the review queue beside the production denial log,
        // per proxy (see makeEgressReview).
        self.reviewQueue = reviewConfigDirectory.map(NetworkReviewQueue.init(configDirectory:))
        self.boxConfigDirectory = reviewConfigDirectory
        self.denialRecorder = denialRecorder
    }

    #endif

    /// Open a protected workspace at `workspace`.
    ///
    /// On failure the workspace is not active. Linux refuses before a mount.
    /// The workspace host process is the only production caller.
    static func open(
        _ workspace: WorkingDirectory
    ) -> Result<WorkspaceSessionSupervisor, WorkspaceSessionError> {
        #if os(macOS)
        return open(workspace, lifecycleLog: .production)
        #else
        return .failure(.apply(.containedGuaranteesUnsupported))
        #endif
    }

    #if os(macOS)
    static func open(
        _ workspace: WorkingDirectory,
        lifecycleLog: WorkspaceLifecycleStore,
        runtimeLog: URL? = nil,
        instanceJournal: AgentInstanceJournalStore = .production,
        secretBroker: SecretLaunchBroker? = nil,
        reviewConfigDirectory: URL? = HomeDirectory.process().map {
            RVPolicyPaths.configDirectory(home: $0)
        },
        denialRecorder: (@Sendable (EgressProxyDenial) -> Void)? = nil
    ) -> Result<WorkspaceSessionSupervisor, WorkspaceSessionError> {
        let resolved: String
        switch existingResolvedWorkspacePath(workspace) {
        case .failure(let error):
            return .failure(.apply(error))
        case .success(let path):
            resolved = path
        }
        guard let directory = WorkingDirectory(validating: resolved) else {
            return .failure(.apply(.workspacePathUnresolvable))
        }
        guard let lifeURL = lifecycleLog.file else {
            return .failure(.apply(.sessionRecordFailed))
        }
        let sessions = runtimeLog ?? RuntimeSessionLog.productionURL()
        guard let sessions else {
            return .failure(.apply(.sessionRecordFailed))
        }
        let ownerLock: WorkspaceOwnerLock
        switch WorkspaceRecovery.admit(
            canonicalPath: resolved,
            lifecycleLog: lifeURL,
            runtimeLog: sessions
        ) {
        case .failure(let error):
            return .failure(error)
        case .success(let lock):
            ownerLock = lock
        }
        func releaseAdmission(owner: UUID?) {
            if let owner {
                WorkspaceOwnerRegistry.remove(path: resolved, owner: owner)
            } else {
                WorkspaceOwnerRegistry.cancelOpening(resolved)
            }
            ownerLock.release()
        }
        func failOpen(
            _ boundary: WorkspaceInodeBoundary,
            owner: UUID
        ) -> Result<WorkspaceSessionSupervisor, WorkspaceSessionError> {
            switch boundary.discardAndRestore() {
            case .failure(let cleanup):
                releaseAdmission(owner: owner)
                return .failure(.cleanupFailed(cleanup))
            case .success:
                releaseAdmission(owner: owner)
                return .failure(.apply(.sessionRecordFailed))
            }
        }
        switch rejectWorkspaceInodeAlias(resolved) {
        case .failure(let error):
            releaseAdmission(owner: nil)
            return .failure(.apply(error))
        case .success:
            break
        }
        if blockingWorkIsCancelled() {
            releaseAdmission(owner: nil)
            return .failure(.apply(.cancelled))
        }
        let boundary: WorkspaceInodeBoundary
        switch establishWorkspaceInodeBoundary(at: resolved) {
        case .failure(let error):
            releaseAdmission(owner: nil)
            return .failure(.apply(error))
        case .success(let established):
            boundary = established
        }
        guard boundary.remainsEstablished() else {
            _ = boundary.discardAndRestore()
            releaseAdmission(owner: nil)
            return .failure(.apply(.workspaceInodeBoundaryFailed))
        }
        let id = WorkspaceSessionID()
        guard WorkspaceOwnerRegistry.adopt(resolved, owner: id.rawValue) else {
            _ = boundary.discardAndRestore()
            WorkspaceOwnerRegistry.cancelOpening(resolved)
            ownerLock.release()
            return .failure(.apply(.workspaceInodeBoundaryFailed))
        }
        let createdAt = Date()
        let snapshotFile = WorkspaceRecovery.snapshotURL(
            directory: lifeURL.deletingLastPathComponent(),
            id: id.rawValue
        )
        let snapshotIdentity: (device: UInt64, inode: UInt64)
        switch WorkspaceRecovery.writeSnapshot(boundary.snapshotStamps(), to: snapshotFile) {
        case .failure:
            return failOpen(boundary, owner: id.rawValue)
        case .success(let identity):
            snapshotIdentity = identity
        }
        guard let token = ownerLock.token else {
            _ = removeSnapshot(snapshotFile.path, device: snapshotIdentity.device, inode: snapshotIdentity.inode)
            return failOpen(boundary, owner: id.rawValue)
        }
        let durable = boundary.recoveryIdentity(
            lockPath: ownerLock.path,
            lockDevice: ownerLock.device,
            lockInode: ownerLock.inode,
            ownerToken: token,
            snapshotPath: snapshotFile.path,
            snapshotDevice: snapshotIdentity.device,
            snapshotInode: snapshotIdentity.inode
        )
        let recorded = lifecycleLog.append(
            WorkspaceLifecycleRecord(
                kind: .created,
                workspace: id.rawValue,
                originalPath: directory.rawValue,
                protectedPath: directory.rawValue,
                volumeDevice: durable.volumeDevice,
                disk: durable.disk,
                runtime: nil,
                recordedAt: createdAt,
                identity: durable
            )
        )
        if case .failure(let error) = recorded {
            _ = removeSnapshot(snapshotFile.path, device: snapshotIdentity.device, inode: snapshotIdentity.inode)
            switch boundary.discardAndRestore() {
            case .failure(let cleanup):
                releaseAdmission(owner: id.rawValue)
                return .failure(.cleanupFailed(cleanup))
            case .success:
                releaseAdmission(owner: id.rawValue)
                return .failure(.apply(error))
            }
        }
        retireOrphanMarker(savedPath: boundary.savedPath) // `.created` owns recovery now
        let supervisor = WorkspaceSessionSupervisor(
            id: id,
            original: directory,
            protected: directory,
            createdAt: createdAt,
            boundary: boundary,
            lifecycleLog: lifecycleLog,
            ownerLock: ownerLock,
            instanceJournal: instanceJournal,
            secretBroker: secretBroker,
            reviewConfigDirectory: reviewConfigDirectory,
            denialRecorder: denialRecorder
        )
        let activated = supervisor.state.withLock { $0.close.activate() }
        guard activated else {
            switch boundary.discardAndRestore() {
            case .success:
                _ = lifecycleLog.append(
                    WorkspaceLifecycleRecord(
                        kind: .closed,
                        workspace: id.rawValue,
                        originalPath: directory.rawValue,
                        protectedPath: directory.rawValue,
                        volumeDevice: durable.volumeDevice,
                        disk: durable.disk,
                        runtime: nil,
                        recordedAt: Date(),
                        identity: durable
                    )
                )
            case .failure:
                break
            }
            releaseAdmission(owner: id.rawValue)
            return .failure(.apply(.workspaceInodeBoundaryFailed))
        }
        // Plan 5.3: keys in the project's files become placeholders in the
        // box copy before any runtime starts; publish puts the real ones back.
        // Fails closed: a copy rv could not mask never reaches a runtime.
        switch BoxCopySecretMask.maskTree(
            root: URL(fileURLWithPath: directory.rawValue),
            mint: BoxMaskMint.forProject(directory.rawValue, configDirectory: reviewConfigDirectory))
        {
        case .failure(let refusal):
            StderrWriter.write(Data(("rv stopped the box from starting: " + refusal.message + "\n").utf8))
            // The refusal is the answer, whatever closing the unused box says.
            _ = supervisor.finish(publish: false)
            return .failure(.apply(.resourceStagingFailed(refusal.message)))
        case .success(let masked):
            if let line = masked.summary { StderrWriter.write(Data((line + "\n").utf8)) }
            supervisor.boxCopyMask.withLock { $0 = masked }
        }
        supervisor.beginLiveReview()
        return .success(supervisor)
    }

    /// Start the live-approval applier: approved network rules load into
    /// every live per-runtime proxy within one interval, no restart. No-op
    /// without a review queue (fail closed). The loop holds self weakly, so
    /// a missed cancel still ends at deallocation.
    func beginLiveReview() {
        guard reviewQueue != nil else { return }
        let task = Task { [weak self] in
            while true {
                guard let self else { break }
                if Task.isCancelled { break }
                await self.applyLiveNetworkApprovals()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        // Atomic claim: exactly one caller's task survives; a racing
        // duplicate is cancelled instead of leaking a second poller.
        let installed = state.withLock { state -> Bool in
            guard state.reviewTask == nil else { return false }
            state.reviewTask = task
            return true
        }
        if installed == false {
            task.cancel()
        }
    }

    /// One approval sweep: newly-approved rules move from the review queue
    /// to every live per-runtime proxy. Idempotent; safe to call directly
    /// (tests do). With no live runtime the sweep consumes nothing, so
    /// approvals pend until a runtime exists to receive them.
    func applyLiveNetworkApprovals(now: Date = Date()) async {
        guard let queue = reviewQueue else { return }
        let proxies = state.withLock { $0.children.values.map(\.egressProxy) }
        guard proxies.isEmpty == false else { return }
        // Credentialed instances ignore instance-wide rules by design
        // (EgressProxy.supplementAdmits): per-runtime grant updates arrive
        // with per-runtime review identity (T4 seam). Until then, when no
        // live proxy enforces the supplement the sweep consumes nothing —
        // approvals stay pending instead of being applied to a channel
        // nothing enforces and recorded as loaded.
        guard proxies.contains(where: \.enforcesSupplement) else { return }
        guard let push = await queue.applyResolved(now: now) else { return }
        // Record only what enforcing proxies accepted: a refused (stale)
        // push must not present as loaded. Pushes carry the full live
        // set, so every enforcing instance accepting the generation means
        // exactly this set is live on each of them.
        let accepted = proxies
            .filter(\.enforcesSupplement)
            .map { $0.updateSupplement(push.rules, generation: push.generation) }
            .min()
        if let accepted, accepted >= push.generation {
            await queue.recordLoaded(
                rules: push.rules, generation: accepted,
                approvalIDs: push.approvalIDs, now: now)
        }
    }

    private func cancelLiveReview() {
        state.withLock {
            $0.reviewTask?.cancel()
            $0.reviewTask = nil
        }
    }

    /// Drop the kernel lock without publishing. Tests use this to simulate process death.
    func abandonForCrashSimulation() {
        state.withLock { $0.abandoned = true }
        WorkspaceOwnerRegistry.remove(path: original.rawValue, owner: id.rawValue)
        ownerLock.release()
    }

    deinit {
        cancelLiveReview()
        secretBroker?.stop()
        for child in state.withLock({ Array($0.children.values) }) {
            child.egressProxy.stop()
        }
        let abandoned = state.withLock { $0.abandoned }
        if abandoned {
            let children = state.withLock { Array($0.children.values) }
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline, children.contains(where: { $0.watchFinished == false }) {
                usleep(10_000)
            }
            ownerLock.release()
            return
        }
        let children = state.withLock { Array($0.children.values) }
        for child in children {
            child.stop.request()
            _ = stopOwnedSession(leader: child.live.pid, reap: false)
        }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, children.contains(where: { $0.watchFinished == false }) {
            usleep(10_000)
        }
        let discard = state.withLock { state -> Bool in
            // A close that never reached `.closed` leaves the volume mounted.
            // Dropping the supervisor puts the original directory back once
            // every child is gone. A successful close has already released it.
            guard state.close.lifecycle != .closed, boundary.isReleased == false else {
                return false
            }
            return children.allSatisfy { $0.watchFinished && $0.isProcessGone }
        }
        if discard {
            _ = boundary.discardAndRestore()
        }
        WorkspaceOwnerRegistry.remove(path: original.rawValue, owner: id.rawValue)
        ownerLock.release()
    }

    var snapshot: RVWorkspaceSession {
        state.withLock { state in
            RVWorkspaceSession(
                id: id,
                originalPath: original,
                protectedPath: protected,
                createdAt: createdAt,
                phase: state.close.lifecycle,
                policyWorkspace: original
            )
        }
    }

    var protectedPath: String { protected.rawValue }
    var volumeDevice: UInt64 { boundary.volumeDeviceIdentifier }
    var publishCount: Int { state.withLock { $0.publishCount } }

    /// Identity-aware production entry point. Prepares the trusted
    /// selection into an immutable launch, then dispatches it. Product
    /// callers stay denied at the authorization layer; the future
    /// redemption flow will call prepare and dispatch separately across
    /// the authorization boundary.
    func launchAgent(
        selection: ResolvedAgentLaunch, arguments: [String], io: IsolatedIO,
        admission: RuntimeAdmissionConfiguration,
        sessionStore: RuntimeSessionStore, runningLimit: Int? = nil,
        host: WorkspaceHostID, generation: WorkspaceHostGeneration,
        requestID: UUID? = nil
    ) -> Result<RunningRuntime, WorkspaceSessionError> {
        switch prepareIdentityLaunch(
            selection: selection, arguments: arguments, io: io,
            host: host, generation: generation, requestID: requestID
        ) {
        case .failure(let error):
            return .failure(.preparationFailed(error))
        case .success(let prepared):
            return dispatchPreparedLaunch(
                prepared, sessionStore: sessionStore,
                admission: admission, runningLimit: runningLimit
            )
        }
    }

    /// Freezes one identity-launch proposal into an immutable prepared
    /// operation without executing anything.
    ///
    /// Preparation resolves the effective working directory, compiles the
    /// containment profile, builds the resource manifest, resolves
    /// productive-workspace facts, freezes the effective non-secret
    /// environment, and builds the PR1 `WorkspaceLaunchIntent` from those
    /// trusted resolved inputs. It never spawns a process (no workload and
    /// no `git`: commit-identity seeding is disabled on this path), mints
    /// no `AgentInstance`, issues no `RuntimeCapability`, opens no
    /// admission authority, creates no PTY child, releases no credentials,
    /// and mutates no policy. Observable host effects are confined to
    /// filesystem reads plus idempotent RV-managed directory creation.
    ///
    /// Validation order is fixed: selection consistency, credential gate,
    /// profile correspondence, command, custom executable measurement,
    /// IO mapping, cwd resolution, volume anchor, intent construction,
    /// containment preparation, environment freeze, anchored cwd identity
    /// capture (same resolution), then lifecycle check with atomic store
    /// insert.
    func prepareIdentityLaunch(
        selection: ResolvedAgentLaunch,
        arguments: [String],
        io: IsolatedIO,
        wall wallKind: WorkspaceLaunchWallKind = .cage,
        host: WorkspaceHostID,
        generation: WorkspaceHostGeneration,
        requestID: UUID? = nil,
        hostEnvironment: [String: String]? = nil,
        now: Date = Date(),
        timeToLive: TimeInterval = PreparedLaunchLimits.timeToLiveSeconds
    ) -> Result<PreparedWorkspaceLaunch, PreparedLaunchError> {
        let kind: PreparedSelectionKind
        switch verifyPreparedSelection(selection) {
        case .failure(let error):
            return .failure(error)
        case .success(let verified):
            kind = verified
        }
        guard isCredentialFreeSelection(selection) else {
            return .failure(.credentialStagingNotSupported)
        }
        let effectiveProfile: RuntimeResourceProfile?
        switch committedEffectiveProfile(kind: kind, selection: selection) {
        case .failure(let error):
            return .failure(error)
        case .success(let profile):
            effectiveProfile = profile
        }
        // Plan piece 1.2: the wall is resolved here and bound into the
        // intent below, so the owner reviews (and the permit authorizes)
        // the agent together with the wall it runs behind.
        let walled: BoxIdentityWallLaunch
        switch BoxIdentityWall.resolve(
            kind: wallKind, named: kind.isNamed,
            definitionID: selection.resolved.definition.id.rawValue,
            hostExecutable: selection.executable, arguments: arguments,
            profile: effectiveProfile
        ) {
        case .failure(.invalidCommand):
            return .failure(.invalidCommand)
        case .failure(let refusal):
            return .failure(.wallUnavailable(refusal))
        case .success(let resolved):
            walled = resolved
        }
        let command = walled.command
        // M4: measure the custom executable now. The intent below records
        // the expected digest; the spawn commit re-measures adjacent to
        // posix_spawn, so a swap between prepare and spawn still refuses.
        if case .custom(let digest) = kind {
            guard verifyExecutableContentDigest(
                path: selection.executable,
                expectedSHA256: digest,
                expectedByteCount: measureExecutableSize(atPath: selection.executable)
            ) else {
                return .failure(.executableDigestMismatch)
            }
        }
        guard let intentIO = preparedLaunchIO(from: io) else {
            return .failure(.unsupportedIO)
        }
        let policyWorkspace = snapshot.policyWorkspace
        let resolved: String
        switch existingResolvedWorkspacePath(policyWorkspace) {
        case .failure(let error):
            return .failure(.preparationFailed(error))
        case .success(let path):
            resolved = path
        }
        // A closed workspace reports inactive, not a boundary failure:
        // close detaches the mounted volume, so the anchor below would
        // fail against the restored original. Precedence only — the
        // insert-time check below remains the atomic one.
        let preActive = state.withLock({ $0.close.acceptsRuntime })
        guard preActive else {
            return .failure(.workspaceNotActive)
        }
        // Anchor before the slow containment work: the resolved workspace
        // must be the boundary volume, not a directory swapped in before
        // preparation. A swap planted here would otherwise be stamped as
        // truth below and pass every later self-consistency check.
        guard cwdAnchoredToVolume(resolved) else {
            return .failure(.preparationFailed(.workspaceInodeBoundaryFailed))
        }
        let intentResult: Result<WorkspaceLaunchIntent, WorkspaceLaunchIntentError>
        switch kind {
        case .named(let definition):
            intentResult = WorkspaceLaunchIntent.makeNamed(
                definition: definition,
                revision: selection.resolved.revision,
                resolvedExecutable: selection.executable,
                workspaceSessionID: id,
                workingDirectory: resolved,
                arguments: arguments,
                io: intentIO,
                wall: walled.wall
            )
        case .custom(let digest):
            intentResult = WorkspaceLaunchIntent.makeCustom(
                executable: selection.executable,
                expectedContentDigestSHA256: digest,
                workspaceSessionID: id,
                workingDirectory: resolved,
                arguments: arguments,
                io: intentIO,
                wall: walled.wall
            )
        }
        let intent: WorkspaceLaunchIntent
        switch intentResult {
        case .failure(let error):
            return .failure(.invalidIntent(error))
        case .success(let built):
            intent = built
        }
        let plan = compileContainedPlan(workspace: policyWorkspace)
        let compiled: IsolatedLaunchRequest
        let compiledResult: Result<IsolatedLaunchRequest, IsolationApplyError>
        if let microVM = walled.microVM {
            compiledResult = prepareMicroVM(
                plan.isolationPlan(), command, options: microVM, resourceProfile: walled.profile
            )
        } else {
            compiledResult = prepareSeatbelt(
                plan.isolationPlan(), command,
                resourceProfile: effectiveProfile,
                legacyAgentIntegration: false,
                gitIdentity: { _ in (nil, nil) }
            )
        }
        switch compiledResult {
        case .failure(let error):
            return .failure(.preparationFailed(error))
        case .success(let request):
            compiled = request.withIO(io)
        }
        guard compiled.containedWorkspacePath == resolved else {
            return .failure(.preparationFailed(.workspacePathUnresolvable))
        }
        // A guest has no host productive facts (no host PATH, home or
        // grants): the image defines them. The cage must have them.
        guard let productive = compiled.productive
            ?? (walled.microVM == nil ? nil : ProductiveWorkspaceResolution())
        else {
            return .failure(.preparationFailed(.containedGuaranteesUnsupported))
        }
        let frozenHost = hostEnvironment ?? ProcessInfo.processInfo.environment
        // A guest projects no host environment (`guestProjectionV1`): the
        // spawn builds it from the image, the per-runtime proxy binding and
        // the profile's forwarded names. The frozen snapshot is empty.
        let entries: [String] = walled.microVM != nil ? [] : containedRuntimeEnvironment(
            workspace: resolved,
            io: io,
            agentBin: nil,
            resources: compiled.resources,
            // No shared proxy (REQ-2-1): preparation mints no runtime, so it
            // mints no proxy either, and the frozen environment omits proxy
            // variables (fail closed) until T4 substitutes the per-runtime
            // port at dispatch.
            egressProxyPort: nil,
            hostEnvironment: frozenHost,
            keychain: [],
            productive: productive
        )
        let environment = WorkspaceLaunchEnvironmentSnapshot(entries: entries)
        guard environment.totalBytes <= PreparedLaunchLimits.maxFrozenEnvironmentBytes else {
            return .failure(.environmentTooLarge)
        }
        guard let cwdIdentity = captureCwdIdentity(policyWorkspace: policyWorkspace),
            // The stamp must describe the same resolution this preparation
            // validated and built upon: a swap during the slow containment
            // work above that changed canonical resolution fails here
            // rather than leaving intent and stamp divergent.
            cwdIdentity.resolvedPath == resolved,
            // Re-anchor after the slow work: still the boundary volume.
            cwdIdentity.device == boundary.volumeDeviceIdentifier
        else {
            return .failure(.preparationFailed(.workspaceInodeBoundaryFailed))
        }
        let prepared = PreparedWorkspaceLaunch(
            binding: PreparedLaunchBinding(
                workspace: id, host: host, generation: generation,
                preparedLaunchID: PreparedLaunchID()
            ),
            requestID: requestID,
            intent: intent,
            intentDigest: intent.canonicalDigest,
            preparedAt: now,
            expiresAt: now.addingTimeInterval(timeToLive),
            selection: selection,
            command: command,
            resolvedWorkspacePath: resolved,
            cwdIdentity: cwdIdentity,
            io: io,
            environment: environment,
            productive: productive,
            launchRequest: compiled,
            // Prepare-time value (nil: no runtime, no proxy); the spawn
            // body's live read is the per-runtime port.
            egressProxyPort: nil,
            hook: selection.resolved.definition.hookHost,
            stagingAgent: DefinitionStagingTag(selection.resolved.definition)
        )
        enum InsertOutcome { case inserted, inactive, full }
        let outcome = state.withLock { state -> InsertOutcome in
            guard state.close.acceptsRuntime else {
                return .inactive
            }
            return preparedLaunches.insert(prepared, now: now) ? .inserted : .full
        }
        switch outcome {
        case .inserted:
            return .success(prepared)
        case .inactive:
            return .failure(.workspaceNotActive)
        case .full:
            return .failure(.storeFull)
        }
    }

    /// Dispatches a retained prepared launch: the only consumer of
    /// `PreparedWorkspaceLaunch` execution state.
    ///
    /// Consumes retained state exclusively: the compiled request, command,
    /// resolved path, IO, frozen environment, productive facts, and manifest
    /// all come from `prepared`. Nothing is re-resolved: no definition
    /// lookup, no link lookup, no profile selection, no cwd choice, no argv
    /// parsing, no environment resolution. Only runtime instance data is
    /// generated here (session, capability, instance, process group,
    /// admission descriptors), which cannot substitute launch semantics.
    /// (The retained egress port is the prepare-time value (nil); the spawn
    /// body's live read is the per-runtime port, which T4 substitutes into
    /// the frozen environment at dispatch. The retained copy exists for
    /// audit completeness and future redemption checks.)
    ///
    /// Internal and unreachable from any product request: identity
    /// operations stay denied at the authorization layer, so only tests
    /// and the direct `launchAgent` path exercise this. Authorized
    /// production dispatch goes through `redeemPreparedLaunch` (permit
    /// acceptance); this entry never dispatches from a bare
    /// `PreparedLaunchID` and consumes the prepared entry once an
    /// establishment is attempted, so sequential re-dispatch fails and no
    /// dangling redeemable entry survives a direct launch.
    ///
    /// Freshness is checked here and re-checked at spawn commit inside the
    /// spawn critical section, so an invalidation or expiry landing
    /// between the two still fails the launch.
    func dispatchPreparedLaunch(
        _ prepared: PreparedWorkspaceLaunch,
        sessionStore: RuntimeSessionStore,
        admission: RuntimeAdmissionConfiguration,
        runningLimit: Int? = nil,
        spawnFault: RuntimeSpawnFault? = nil,
        now: Date = Date()
    ) -> Result<RunningRuntime, WorkspaceSessionError> {
        let fresh = state.withLock { state in
            state.close.acceptsRuntime
                && prepared.binding.workspace == id
                && preparedLaunches.isUsable(prepared.binding.preparedLaunchID, now: now)
        }
        guard fresh else {
            return .failure(.unknownPreparedLaunch)
        }
        // Retained state must still be credential-free and must correspond
        // to the bound intent: re-derive the digest from retained parts and
        // require equality. Any drift fails closed.
        guard isCredentialFreeSelection(prepared.selection),
            retainedIntentMatches(prepared)
        else {
            return .failure(.unknownPreparedLaunch)
        }
        var request = prepared.launchRequest
        if let spawnFault {
            request = request.withSpawnFault(spawnFault)
        }
        let outcome = establishRuntime(
            request: request,
            expectedWorkspacePath: prepared.resolvedWorkspacePath,
            preparedEnvironment: prepared.launchRequest.microVMProfile == nil
                ? prepared.environment.entries : nil,
            host: prepared.hook,
            stagingAgent: prepared.stagingAgent,
            sessionStore: sessionStore,
            admission: admission,
            runningLimit: runningLimit,
            // Defense in depth: the credential-free gates above forbid
            // keychain entries, and this reader stages nothing even if a
            // gate ever regresses.
            keychainReader: .denied,
            agentDefinition: prepared.selection.resolved.definition,
            preparedID: prepared.binding.preparedLaunchID,
            executableVerification: Self.executableVerification(for: prepared),
            now: now
        )
        preparedLaunches.remove(prepared.binding.preparedLaunchID)
        return outcome
    }

    /// Redeems one authenticated commit: the only path from a prepared
    /// operation to an authorized dispatch.
    ///
    /// Ordering (each phase documented with its failure direction):
    ///
    /// 1. Replay check. A recorded outcome for this authorization ends the
    ///    attempt with history: a lost reply or duplicate delivery never
    ///    dispatches again.
    /// 2. In-flight check. An accepted-but-unrecorded operation reports
    ///    `.redemptionAlreadyAccepted`: the concurrent holder owns the
    ///    single dispatch.
    /// 3. Atomic accept. Under the lifecycle lock: workspace active,
    ///    capacity available, then the store moves prepared→accepted at
    ///    most once, verifying expiry, live cwd identity, and every
    ///    binding. Refusal spends nothing and records nothing. Success is
    ///    the linearization point: from here the authorization is spent —
    ///    never back to prepared, never a second acceptance, even if the
    ///    spawn below fails.
    /// 4. Retained-state re-verification (credential-free, intent
    ///    correspondence, assurance). Pure functions of the immutable
    ///    retained state; failure is recorded, never dispatched.
    /// 5. Dispatch of the retained state (compiled request, command,
    ///    resolved path, IO, frozen environment, productive facts,
    ///    manifest). Nothing is re-resolved. The spawn critical section
    ///    re-checks acceptance, lifecycle, capacity, and live cwd identity
    ///    adjacent to `posix_spawn`, so a close or cwd swap that wins the
    ///    race fails the launch instead.
    /// 6. The terminal outcome is recorded for replay-safe replies.
    ///
    /// Close interleaving is always safe: close-before-accept refuses (no
    /// launch); accept-before-close fails at spawn commit (no launch, the
    /// authorization stays spent); spawn-commit-before-close launches once
    /// under normal lifecycle semantics (close then reaps it).
    func redeemPreparedLaunch(
        commit: HostRedemptionCommit,
        sessionStore: RuntimeSessionStore,
        admission: RuntimeAdmissionConfiguration,
        runningLimit: Int? = nil,
        spawnFault: RuntimeSpawnFault? = nil,
        now: Date = Date(),
        // Test seam: runs after the entry checks pass, before the
        // atomic accept. Lets tests force accept-race interleaves.
        preAcceptHook: (@Sendable () -> Void)? = nil
    ) -> HostRedemptionResult {
        if let recorded = preparedLaunches.recordedResult(
            authorization: commit.authorizationID
        ) {
            switch recorded {
            case .launched(let runtime, let instance):
                return .launched(runtime: runtime, instance: instance)
            case .failed:
                return .failed(accepted: true, error: .apply(.lifetimeBoundaryFailed))
            }
        }
        if preparedLaunches.isAccepted(commit.preparedID) {
            return .failed(accepted: true, error: .redemptionAlreadyAccepted)
        }
        guard commit.workspace == id else {
            return .failed(accepted: false, error: .unknownPreparedLaunch)
        }
        let policyWorkspace = snapshot.policyWorkspace
        guard let liveCwd = captureCwdIdentity(policyWorkspace: policyWorkspace) else {
            return .failed(accepted: false, error: .unknownPreparedLaunch)
        }
        preAcceptHook?()
        enum AcceptOutcome {
            case refused
            case accepted(PreparedWorkspaceLaunch)
        }
        let outcome = state.withLock { state -> AcceptOutcome in
            guard state.close.acceptsRuntime else {
                return .refused
            }
            if let runningLimit {
                let running = state.children.values.filter { $0.watchFinished == false }.count
                if running >= runningLimit {
                    return .refused
                }
            }
            guard let accepted = preparedLaunches.accept(
                commit.preparedID, now: now, liveCwd: liveCwd,
                verifying: { Self.commitMatches($0, commit: commit) }
            ) else {
                return .refused
            }
            return .accepted(accepted)
        }
        guard case .accepted(let prepared) = outcome else {
            // A concurrent winner accepted between this attempt's checks
            // and its accept. The winner records its outcome (clearing
            // the marker atomically), so the ledger wins over the marker:
            // a recorded outcome for this authorization is the
            // authoritative reply, an in-flight marker reports the
            // concurrent acceptance, and unknown here means nobody
            // accepted.
            if let recorded = preparedLaunches.recordedResult(
                authorization: commit.authorizationID
            ) {
                switch recorded {
                case .launched(let runtime, let instance):
                    return .launched(runtime: runtime, instance: instance)
                case .failed:
                    return .failed(accepted: true, error: .apply(.lifetimeBoundaryFailed))
                }
            }
            if preparedLaunches.isAccepted(commit.preparedID) {
                return .failed(accepted: true, error: .redemptionAlreadyAccepted)
            }
            return .failed(accepted: false, error: .unknownPreparedLaunch)
        }
        // The accepted transition committed. From here every path records
        // an outcome; nothing returns to prepared.
        guard isCredentialFreeSelection(prepared.selection),
            retainedIntentMatches(prepared),
            Self.redemptionAssuranceSatisfied(
                required: prepared.selection.resolved.definition.requiredAssurance)
        else {
            preparedLaunches.recordResult(
                authorization: commit.authorizationID,
                preparedID: prepared.binding.preparedLaunchID,
                result: .failed)
            return .failed(accepted: true, error: .apply(.lifetimeBoundaryFailed))
        }
        var request = prepared.launchRequest
        if let spawnFault {
            request = request.withSpawnFault(spawnFault)
        }
        let dispatched = establishRuntime(
            request: request,
            expectedWorkspacePath: prepared.resolvedWorkspacePath,
            preparedEnvironment: prepared.launchRequest.microVMProfile == nil
                ? prepared.environment.entries : nil,
            host: prepared.hook,
            stagingAgent: prepared.stagingAgent,
            sessionStore: sessionStore,
            admission: admission,
            runningLimit: runningLimit,
            // Defense in depth: the credential-free gates forbid keychain
            // entries, and this reader stages nothing even if a gate ever
            // regresses.
            keychainReader: .denied,
            agentDefinition: prepared.selection.resolved.definition,
            acceptedID: prepared.binding.preparedLaunchID,
            cwdVerification: CwdCommitVerification(
                policyWorkspacePath: policyWorkspace.rawValue,
                expected: prepared.cwdIdentity),
            executableVerification: Self.executableVerification(for: prepared),
            now: now
        )
        switch dispatched {
        case .failure(let error):
            preparedLaunches.recordResult(
                authorization: commit.authorizationID,
                preparedID: prepared.binding.preparedLaunchID,
                result: .failed)
            return .failed(accepted: true, error: error)
        case .success(let running):
            guard let instance = agentInstances.instance(forRuntime: running.id) else {
                preparedLaunches.recordResult(
                    authorization: commit.authorizationID,
                    preparedID: prepared.binding.preparedLaunchID,
                    result: .failed)
                return .failed(accepted: true, error: .apply(.lifetimeBoundaryFailed))
            }
            preparedLaunches.recordResult(
                authorization: commit.authorizationID,
                preparedID: prepared.binding.preparedLaunchID,
                result: .launched(runtime: running.id, instance: instance.id))
            return .launched(runtime: running.id, instance: instance.id)
        }
    }

    /// Exact commit↔prepared correspondence. No shortcuts: full binding
    /// quadruple, intent digest, kind, and (for named launches) definition
    /// id plus revision. Same definition id, same executable, or same
    /// workspace alone never suffices.
    static func commitMatches(
        _ prepared: PreparedWorkspaceLaunch,
        commit: HostRedemptionCommit
    ) -> Bool {
        guard prepared.binding.workspace == commit.workspace,
            prepared.binding.host == commit.host,
            prepared.binding.generation == commit.generation,
            prepared.binding.preparedLaunchID == commit.preparedID,
            prepared.intentDigest == commit.intentDigest,
            Self.redemptionKind(of: prepared.intent) == commit.kind
        else {
            return false
        }
        switch commit.kind {
        case .launchCustom:
            return commit.definitionID == nil && commit.definitionRevision == nil
        case .launchAgent:
            guard let definitionID = commit.definitionID,
                let revision = commit.definitionRevision
            else {
                return false
            }
            return prepared.selection.resolved.definition.id == definitionID
                && prepared.selection.resolved.revision == revision
        }
    }

    static func redemptionKind(of intent: WorkspaceLaunchIntent) -> HostRedemptionKind {
        switch intent.target {
        case .named: .launchAgent
        case .custom: .launchCustom
        }
    }

    /// True when the live resolved workspace path is still the boundary
    /// volume (same device as the held volume descriptor). Anchors
    /// preparation against pre-prepare swaps; redemption needs only
    /// stamp equality because the retained stamp was anchored here.
    func cwdAnchoredToVolume(_ resolved: String) -> Bool {
        guard let identity = workspacePathIdentity(resolved),
            identity.isDirectory
        else {
            return false
        }
        return identity.device == boundary.volumeDeviceIdentifier
    }

    /// Explicit assurance gate: redemption establishes exactly
    /// `.launchObserved` (RV spawned and observed the launch; content and
    /// signing unverified). Every level at or below it passes; any future
    /// stronger requirement fails closed. Exhaustive over
    /// `ExecutableAssurance`: adding a level forces an explicit decision
    /// here at compile time. Human authorization never upgrades assurance.
    static func redemptionAssuranceSatisfied(required: ExecutableAssurance) -> Bool {
        switch required {
        case .unattested: true
        case .launchObserved: true
        }
    }

    /// Safe description of one prepared launch, or nil when absent or
    /// expired. Point-in-time and non-authoritative; never returns
    /// retained execution state.
    func describePreparedLaunch(_ id: PreparedLaunchID, now: Date = Date()) -> PreparedLaunchDescription? {
        preparedLaunches.description(for: id, now: now)
    }

    /// Explicitly invalidates one prepared launch. Idempotent. Takes the
    /// lifecycle lock (ordering: lifecycle, then store) so removal is
    /// mutually exclusive with the spawn-commit check: an invalidation
    /// racing dispatch either lands before the commit check (dispatch
    /// fails) or after the spawn commits (too late, correctly).
    func invalidatePreparedLaunch(_ id: PreparedLaunchID) {
        state.withLock { _ in
            preparedLaunches.remove(id)
        }
    }

    /// Derives spawn-commit executable verification from the retained
    /// prepared record. Custom selections re-measure the exact retained
    /// executable path against the authorized digest; named selections
    /// carry no pinned digest (weak-only) and verify nothing. A selection
    /// that no longer verifies yields a verification that can never
    /// match, failing closed at spawn commit. The dispatch-captured size
    /// bounds the commit hash; dispatch runs outside the state lock, so
    /// the stat here never stalls other operations.
    static func executableVerification(
        for prepared: PreparedWorkspaceLaunch
    ) -> ExecutableCommitVerification? {
        guard case .success(let kind) = verifyPreparedSelection(prepared.selection) else {
            return ExecutableCommitVerification(
                executablePath: prepared.command.executable,
                expectedSHA256: "unverifiable-selection",
                expectedByteCount: nil
            )
        }
        guard case .custom(let digest) = kind else { return nil }
        return ExecutableCommitVerification(
            executablePath: prepared.command.executable,
            expectedSHA256: digest,
            expectedByteCount: measureExecutableSize(atPath: prepared.command.executable)
        )
    }

    /// Re-derives the intent from retained parts and requires the identical
    /// digest, proving the retained selection, profile, cwd, argv, and IO
    /// correspond to the bound intent instead of having drifted after
    /// preparation.
    private func retainedIntentMatches(_ prepared: PreparedWorkspaceLaunch) -> Bool {
        guard case .success(let kind) = verifyPreparedSelection(prepared.selection),
            case .success(let effectiveProfile) = committedEffectiveProfile(
                kind: kind, selection: prepared.selection
            ),
            // The wall is re-derived from retained parts too: the bound
            // wall kind must still yield the retained command, VM and profile.
            case .success(let walled) = BoxIdentityWall.resolve(
                kind: prepared.intent.wall.kind, named: kind.isNamed,
                definitionID: prepared.selection.resolved.definition.id.rawValue,
                hostExecutable: prepared.selection.executable,
                arguments: prepared.command.arguments,
                profile: effectiveProfile
            ),
            walled.command == prepared.command,
            prepared.launchRequest.command == prepared.command,
            prepared.launchRequest.microVMProfile?.options == walled.microVM,
            prepared.launchRequest.containedWorkspacePath == prepared.resolvedWorkspacePath,
            prepared.io == prepared.launchRequest.io,
            prepared.launchRequest.resources?.profile == walled.profile,
            let intentIO = preparedLaunchIO(from: prepared.io)
        else {
            return false
        }
        let rebuilt: Result<WorkspaceLaunchIntent, WorkspaceLaunchIntentError>
        switch kind {
        case .named(let definition):
            rebuilt = WorkspaceLaunchIntent.makeNamed(
                definition: definition,
                revision: prepared.selection.resolved.revision,
                resolvedExecutable: prepared.selection.executable,
                workspaceSessionID: prepared.binding.workspace,
                workingDirectory: prepared.resolvedWorkspacePath,
                arguments: prepared.command.arguments,
                io: intentIO,
                wall: walled.wall
            )
        case .custom(let digest):
            rebuilt = WorkspaceLaunchIntent.makeCustom(
                executable: prepared.command.executable,
                expectedContentDigestSHA256: digest,
                workspaceSessionID: prepared.binding.workspace,
                workingDirectory: prepared.resolvedWorkspacePath,
                arguments: prepared.command.arguments,
                io: intentIO,
                wall: walled.wall
            )
        }
        guard case .success(let intent) = rebuilt else {
            return false
        }
        return intent.canonicalDigest == prepared.intentDigest
    }

    /// Legacy launches mint no operator-defined AgentInstance. Each runtime
    /// carries `BoxRuntimeIdentity` instead (plan piece 4.4): no authority,
    /// only a principal its asks belong to, cage or micro-VM alike.
    ///
    /// Step 8 (F2): this entry takes no staging tag, so wire-selected
    /// credential staging is unrepresentable here. Filtered credentials
    /// never stage on this path; only unfiltered operator-policy entries
    /// apply. Definition-derived selection exists only on the identity path.
    func launchLegacy(
        host: HookHost?, command: IsolatedCommand,
        plan: ContainedPlan, io: IsolatedIO, resourceProfile: RuntimeResourceProfile? = nil,
        microVM: MicroVMLaunchOptions? = nil,
        admission: RuntimeAdmissionConfiguration, sessionStore: RuntimeSessionStore,
        runningLimit: Int? = nil, timeoutSeconds: UInt64? = nil
    ) -> Result<RunningRuntime, WorkspaceSessionError> {
        launch(host: host, stagingAgent: nil, command: command, plan: plan,
               io: io, resourceProfile: resourceProfile, microVM: microVM, admission: admission,
               sessionStore: sessionStore, runningLimit: runningLimit, agentDefinition: nil,
               runtimeIdentity: BoxRuntimeIdentity.definition(host: host),
               timeoutSeconds: timeoutSeconds)
    }

    /// Start one contained runtime inside this workspace.
    ///
    /// Returns after the Seatbelt handshake. The process keeps running.
    /// A second call does not create another volume.
    func launch(
        host: HookHost?,
        stagingAgent: DefinitionStagingTag? = nil,
        command: IsolatedCommand,
        plan: ContainedPlan,
        io: IsolatedIO = .discard,
        resourceProfile: RuntimeResourceProfile? = nil,
        admission: RuntimeAdmissionConfiguration = .failClosed,
        spawnFault: RuntimeSpawnFault? = nil,
        agentDefinition: AgentDefinition? = nil
    ) -> Result<RunningRuntime, WorkspaceSessionError> {
        launch(
            host: host,
            stagingAgent: stagingAgent,
            command: command,
            plan: plan,
            io: io,
            resourceProfile: resourceProfile,
            admission: admission,
            sessionStore: .production,
            spawnFault: spawnFault,
            agentDefinition: agentDefinition
        )
    }

    func launch(
        host: HookHost?,
        stagingAgent: DefinitionStagingTag? = nil,
        command: IsolatedCommand,
        plan: ContainedPlan,
        io: IsolatedIO,
        resourceProfile: RuntimeResourceProfile? = nil,
        microVM: MicroVMLaunchOptions? = nil,
        admission: RuntimeAdmissionConfiguration,
        sessionStore: RuntimeSessionStore,
        runningLimit: Int? = nil,
        keychainReader: KeychainReader = .live,
        spawnFault: RuntimeSpawnFault? = nil,
        agentDefinition: AgentDefinition? = nil,
        runtimeIdentity: AgentDefinition? = nil,
        timeoutSeconds: UInt64? = nil
    ) -> Result<RunningRuntime, WorkspaceSessionError> {
        let request: IsolatedLaunchRequest
        let prepared: Result<IsolatedLaunchRequest, IsolationApplyError>
        if let microVM {
            // An identity launch reaches a VM only through prepare, permit,
            // redeem (`prepareIdentityLaunch(wall:)`, plan piece 1.2), where
            // the wall is bound into the intent the owner reviewed. This
            // direct entry carries no intent, so it still refuses.
            guard agentDefinition == nil else {
                return .failure(.apply(.backendMismatch))
            }
            prepared = prepareMicroVM(
                plan.isolationPlan(), command, options: microVM, resourceProfile: resourceProfile
            )
        } else {
            prepared = prepareSeatbelt(
                plan.isolationPlan(), command, resourceProfile: resourceProfile,
                legacyAgentIntegration: agentDefinition == nil
            )
        }
        switch prepared {
        case .failure(let error):
            return .failure(.apply(error))
        case .success(let prepared):
            if let spawnFault {
                request = prepared.withIO(io).withSpawnFault(spawnFault)
            } else {
                request = prepared.withIO(io)
            }
        }
        return establishRuntime(
            request: request,
            expectedWorkspacePath: protected.rawValue,
            preparedEnvironment: nil,
            host: host,
            stagingAgent: stagingAgent,
            sessionStore: sessionStore,
            admission: admission,
            runningLimit: runningLimit,
            keychainReader: keychainReader,
            // `runtimeIdentity` names the principal only: preparation above
            // still saw no definition, so the cage profile and VM refusal
            // are unchanged.
            agentDefinition: agentDefinition ?? runtimeIdentity,
            timeoutSeconds: timeoutSeconds
        )
    }

    /// Establishes one runtime from a fully resolved request. Shared by the
    /// legacy direct-launch path (which resolves its request inline above),
    /// prepared dispatch (which consumes retained state), and redemption
    /// dispatch (which consumes accepted state). The workspace check pins
    /// the request to the expected resolved path; a retained environment
    /// bypasses spawn-time resolution entirely, while nil preserves legacy
    /// live resolution. A prepared ID re-validates store usability at spawn
    /// commit (nil skips the check for legacy); an accepted ID plus cwd
    /// verification re-validates the redemption acceptance and live cwd
    /// identity at spawn commit instead.
    private func establishRuntime(
        request: IsolatedLaunchRequest,
        expectedWorkspacePath: String,
        preparedEnvironment: [String]?,
        host: HookHost?,
        stagingAgent: DefinitionStagingTag?,
        sessionStore: RuntimeSessionStore,
        admission: RuntimeAdmissionConfiguration,
        runningLimit: Int?,
        keychainReader: KeychainReader,
        agentDefinition: AgentDefinition?,
        preparedID: PreparedLaunchID? = nil,
        acceptedID: PreparedLaunchID? = nil,
        cwdVerification: CwdCommitVerification? = nil,
        executableVerification: ExecutableCommitVerification? = nil,
        now: Date = Date(),
        timeoutSeconds: UInt64? = nil
    ) -> Result<RunningRuntime, WorkspaceSessionError> {
        guard request.containedWorkspacePath == expectedWorkspacePath else {
            return .failure(.apply(.workspacePathUnresolvable))
        }
        let spawned: Result<WorkspaceChild, WorkspaceSessionError> = spawn(
            request,
            host: host,
            stagingAgent: stagingAgent,
            sessionStore: sessionStore,
            admission: admission,
            register: true,
            runningLimit: runningLimit,
            keychainReader: keychainReader,
            agentDefinition: agentDefinition,
            preparedEnvironment: preparedEnvironment,
            preparedID: preparedID,
            acceptedID: acceptedID,
            cwdVerification: cwdVerification,
            executableVerification: executableVerification,
            now: now,
            timeoutSeconds: timeoutSeconds
        )
        switch spawned {
        case .failure(let error):
            return .failure(error)
        case .success(let child):
            let session = child.live.session
            let live = child.live
            child.start {
                self.noteRuntimeEnded(session, endReason: live.endReason)
            } deathObserved: {
                self.noteDeathObserved(session)
            } settled: {
                self.pruneFinishedRuntimes(limit: WorkspaceControlLimits.maxRuntimes)
            }
            switch waitUntilEstablished(child) {
            case .failure(let error):
                // The attempt was announced but never established. Finish
                // the instance now — the exit watcher would only finish it
                // as already-inactive — so the journal records the outcome
                // promptly with the right reason even if the watcher never
                // fires. Legacy launches without a definition are a no-op.
                _ = agentInstances.finishRuntime(session.id, reason: .establishmentFailed)
                return .failure(error)
            case .success(let running):
                // The box runtime identity (4.4) names a principal and
                // grants nothing: a runtime that already ended before it
                // could be activated (a quick `rv box -- echo`) still ran.
                // Its asks then have no principal and fail closed.
                let identityOnly = agentDefinition?.id.rawValue == AgentDefinitionStore.reservedBoxRuntimeID
                guard agentDefinition == nil || activateRunningInstance(for: child) || identityOnly else {
                    // The runtime established but identity did not. Authority
                    // dies first, then the process is reaped; the launch
                    // reports failure either way.
                    _ = agentInstances.finishRuntime(session.id, reason: .establishmentFailed)
                    _ = cancel(session.id)
                    return .failure(.apply(.lifetimeBoundaryFailed))
                }
                return .success(running)
            }
        }
    }

    /// One runtime, watched on the caller's thread, then the caller closes.
    /// `LocalExecutor` calls this from `rv-executor-apply`, not a cooperative task.
    func runSingleRuntime(
        _ request: IsolatedLaunchRequest,
        host: HookHost?,
        sessionStore: RuntimeSessionStore,
        admission: RuntimeAdmissionConfiguration
    ) -> MountedSeatbeltOutcome {
        switch spawn(
            request,
            host: host,
            sessionStore: sessionStore,
            admission: admission,
            register: false
        ) {
        case .failure(let error):
            return MountedSeatbeltOutcome(
                result: .failure(WorkspaceSessionFailure.isolation(error)),
                publish: false
            )
        case .success(let child):
            let mounted = watchSeatbeltProcess(child.live, stop: child.stop)
            // Unregistered by design: stop the runtime's own proxy here,
            // since noteRuntimeEnded only reaches registered children.
            child.egressProxy.stop()
            noteRuntimeEnded(child.live.session, endReason: child.live.endReason)
            child.live.markWatchFinished()
            return mounted
        }
    }

    func finishSingleRuntime(publish: Bool) -> Result<Void, IsolationApplyError> {
        switch finish(publish: publish) {
        case .success:
            return .success(())
        case .failure(let error):
            return .failure(WorkspaceSessionFailure.isolation(error))
        }
    }

    /// Stop one runtime. The workspace stays mounted and is not published.
    func cancel(
        _ runtime: RuntimeSessionID
    ) -> Result<Void, WorkspaceSessionError> {
        let child = state.withLock { state -> WorkspaceChild? in
            guard state.close.acceptsCancel else { return nil }
            return state.children[runtime]
        }
        guard let child else { return .failure(.unknownRuntime(runtime)) }
        // Claim cancelled before stop or SIGKILL. The watch claims teardown
        // the moment it sees the leader gone, and that claim is once-only.
        // Signalling first lets it journal runtimeEnded for a cancel that is
        // still in progress. An already-dead runtime keeps its reason.
        _ = agentInstances.finishRuntime(runtime, reason: .cancelled)
        // Its own proxy stops with the claim (CON-2-4): a lingering group
        // keeps no route out either. Siblings are untouched.
        child.egressProxy.stop()
        child.stop.request()
        _ = stopOwnedSession(leader: child.live.pid, reap: false)
        guard waitForChildren([child], seconds: 45) else {
            return .failure(.childTeardownFailed)
        }
        return .success(())
    }

    /// Stop every runtime, publish once, and remove the private volume.
    func close() -> Result<Void, WorkspaceSessionError> {
        if state.withLock({ $0.abandoned }) {
            return .failure(.alreadyClosed)
        }
        return finish(publish: true)
    }

    /// Moves an active workspace to `.closing` without stopping children.
    /// Close publishes that phase before teardown, and `runtimeFacts()`
    /// still reports the live terminal for the whole teardown. A later
    /// `close()` still leads the real teardown. Not a client operation.
    func testingBeginClose() -> Bool {
        state.withLock { $0.close.beginCloseWithoutLeader() }
    }

    func savedFile(_ relative: String) -> Data? {
        boundary.savedFileData(relative)
    }

    func controlFiles() -> [WorkspaceControlFile] {
        var descriptors = boundary.heldDescriptors()
        let children = state.withLock { Array($0.children.values) }
        for child in children {
            descriptors.append(contentsOf: child.live.parentDescriptors)
        }
        return descriptors.compactMap(controlFile(of:))
    }

    /// Routes one frame to a runtime's session legacy door. Frame
    /// routing only; sensitive mediation needs the identity door.
    func submitLegacy(
        _ frame: RuntimeActionFrame,
        to runtime: RuntimeSessionID
    ) -> RuntimeAdmissionDecision? {
        let child = state.withLock { $0.children[runtime] }
        guard let child else { return nil }
        return child.live.submitLegacy(frame)
    }

    /// One credentialed proxy per runtime, constructed at the spawn seam
    /// (REQ-2-1): the supervisor mints a fresh credential and maps it to
    /// that runtime's grant alone, so a sibling runtime holds a different
    /// token and is judged against its own grant. No shared open instance
    /// survives for co-tenants to inherit (SEC-2-2, separation — not
    /// cross-cage secrecy on the coarse profile; see `egressProxyURL`).
    /// Borrowed shape:
    /// OpenShell's workload-without-network plus supervisor-owned upstream
    /// (https://raw.githubusercontent.com/NVIDIA/OpenShell/main/crates/openshell-driver-docker/README.md).
    ///
    /// The grant policy is the static workspace policy: which endpoints are
    /// allowed does not change here, only who may use them. The principal is
    /// per-runtime (`egress:<runtime-uuid>`), replacing the workspace-scoped
    /// proposal identity for enforcement (PAT-2-5 direction).
    ///
    /// A bind failure returns a nil port and the contained spawn omits proxy
    /// variables (fail closed: without a proxy the cage has no route out
    /// at all).
    private func makeRuntimeEgress(session: RuntimeSessionID, preferring port: Int? = nil) -> RuntimeEgress {
        let credential = EgressProxyCredential()
        let proxy = EgressProxy(
            grants: [
                credential: EgressGrant(
                    principal: EgressPrincipal(
                        rawValue: "egress:" + session.rawValue.uuidString.lowercased()
                    ),
                    policy: .publicHTTPS
                )
            ],
            record: denialRecorder ?? EgressProxy.productionDenialLog(),
            review: makeEgressReview(),
            upload: uploadMeter,
            allowed: EgressAllowedAudit(workspace: id.rawValue.uuidString, runtime: session.rawValue.uuidString)
        )
        // At today's budget line (`rv budget`), the box's next model call is refused.
        if let line = SpendLine.live() {
            proxy.refuseModelCalls(when: line.isSpent)
        }
        switch proxy.start(preferring: port) {
        case .success(let port):
            return RuntimeEgress(proxy: proxy, credential: credential, port: port)
        case .failure(let error):
            // Fail closed (no proxy, no route out), but say so: without
            // this line a bind failure is indistinguishable from any
            // other "contained agent has no network" cause.
            complain("rv's egress proxy is unavailable, so the box has no network: \(error)")
            return RuntimeEgress(proxy: proxy, credential: credential, port: nil)
        }
    }

    /// Review-queue intake for one per-runtime proxy, beside the denial log
    /// (production or the injected test recorder), which it never replaces.
    /// The proxy calls it for `denied-policy` refusals only. These proxies
    /// are credentialed, so they file the proposal but never name its id in
    /// the refusal body: approvals do not reach them live (see
    /// `EgressProxy.advertisesProposals`). Nil without a queue.
    private func makeEgressReview() -> EgressReviewHook? {
        guard let queue = reviewQueue else { return nil }
        let workspaceID = id
        let workspaceDirectory = original
        return { denial, answer in
            Task {
                let id = await queue.noteDenial(
                    denial,
                    workspace: workspaceID,
                    workspaceDirectory: workspaceDirectory,
                    now: Date()
                )
                answer(id?.rawValue)
            }
        }
    }

    /// The egress proxy serving one runtime, if it is still registered.
    /// Wiring tests use this to address each runtime's instance.
    func egressProxy(for runtime: RuntimeSessionID) -> EgressProxy? {
        state.withLock { $0.children[runtime]?.egressProxy }
    }

    /// The supervisor-minted credential for one runtime, if it is still
    /// registered. Wiring tests present it; production delivery to the cage
    /// arrives with the per-runtime environment (T4 seam).
    func egressCredential(for runtime: RuntimeSessionID) -> EgressProxyCredential? {
        state.withLock { $0.children[runtime]?.egressCredential }
    }

    /// Test seam: observes each per-runtime proxy at construction (see
    /// `egressConstructionHookBox`). Nil disables.
    func setEgressConstructionHook(_ hook: (@Sendable (EgressProxy) -> Void)?) {
        egressConstructionHookBox.withLock { $0 = hook }
    }

    private func spawn(
        _ request: IsolatedLaunchRequest,
        host: HookHost?,
        stagingAgent: DefinitionStagingTag? = nil,
        sessionStore: RuntimeSessionStore,
        admission: RuntimeAdmissionConfiguration,
        register: Bool,
        runningLimit: Int? = nil,
        keychainReader: KeychainReader = .live,
        agentDefinition: AgentDefinition? = nil,
        preparedEnvironment: [String]? = nil,
        preparedID: PreparedLaunchID? = nil,
        acceptedID: PreparedLaunchID? = nil,
        cwdVerification: CwdCommitVerification? = nil,
        executableVerification: ExecutableCommitVerification? = nil,
        now: Date = Date(),
        timeoutSeconds: UInt64? = nil
    ) -> Result<WorkspaceChild, WorkspaceSessionError> {
        let profile = request.seatbeltProfile
        let backend: RuntimeIsolationBackend = request.microVMProfile == nil ? .seatbelt : .microvm
        guard profile != nil || request.microVMProfile != nil,
            let workspace = request.containedWorkspacePath
        else {
            return .failure(.apply(.containedGuaranteesUnsupported))
        }
        // Keychain reads run before the state lock: SecItemCopyMatching can
        // present an unbounded host prompt, and holding the supervisor
        // lock across it would stall cancel/close/launch. Values are
        // reused by the spawn retry, so a launch prompts at most once.
        // Step 8 (F2): only the definition-derived staging tag selects
        // credentials. `host` is routing/metadata and never falls back
        // into selection — a nil tag stages unfiltered entries only.
        let agentName = stagingAgent?.rawValue
        var keychain: [(name: String, value: String)]
        if let resources = request.resources {
            // Organization policy governs these like secrets.json definitions:
            // checked before any read, so a refused launch prompts for nothing.
            let staged = resources.profile.keychain.filter { item in
                guard let filter = item.agents, filter.isEmpty == false else { return true }
                return agentName.map { filter.contains($0) } ?? false
            }
            var refusal: SecretLeaseError?
            if staged.isEmpty == false {
                if let secretBroker {
                    refusal = secretBroker.profileKeychainRefusal(staged)
                } else {
                    refusal = SecretLaunchBroker.profileKeychainRefusal(
                        staged, managed: ManagedPolicyLocation.installed.load())
                }
            }
            if let refusal {
                return .failure(.apply(.resourceStagingFailed(refusal.message)))
            }
            switch resources.keychainEnvironment(forAgent: agentName, reader: keychainReader) {
            case .success(let entries):
                keychain = entries
            case .failure(let staging):
                return .failure(.apply(.resourceStagingFailed(staging.detail)))
            }
        } else {
            keychain = []
        }
        // Secret providers (Keychain, 1Password, Vault, AWS) can prompt or
        // block, so the lease is also taken before the state lock.
        let secretNames = request.resources?.profile.secrets ?? [], warm = BoxWarmPorts.recorded(request.microVMProfile, request.command)
        var lease = SecretLease.empty
        if secretNames.isEmpty == false {
            guard keychainReader.allowsSecrets, let secretBroker else {
                return .failure(.apply(.resourceStagingFailed("secrets are not available on this launch path")))
            }
            // A box agent's git secret is pinned to this project's remote.
            let narrowing = BoxAgentLaunchStaging.narrowing(
                agent: BoxAgentLaunchStaging.agent(
                    executable: request.command.executable, arguments: request.command.arguments),
                workspace: workspace)
            switch secretBroker.lease(names: secretNames, agent: agentName, narrowing: narrowing, gatewayPort: warm?.gateway) {
            case .failure(let error):
                return .failure(.apply(.resourceStagingFailed(error.message)))
            case .success(let leased):
                lease = leased
                keychain += leased.environment
            }
        }
        // Plan 5.3: the cage and the box VM run on the masked box copy, so
        // its masked keys are swapped back at the gateway (never over a
        // variable already set). The VM's own copy keeps the placeholders
        // of an earlier session; they are stable per project, so they match.
        if keychainReader.allowsSecrets, let secretBroker {
            let masked = secretBroker.leaseMasked(boxCopyMask.withLock { $0 }, taken: Set(keychain.map { $0.name }))
            lease = lease.merging(masked)
            keychain += masked.environment
        }
        // Per-runtime egress, minted before the commit lock: the port must
        // be known to freeze into the child's environment, and a socket bind
        // must not run under the supervisor lock. On every failure below the
        // proxy is stopped (fail closed, no leak); on success it attaches to
        // the child and dies with it (CON-2-4).
        // A micro-VM is sized by its own options: the policy deadline is a
        // Seatbelt cap, and an explicit one is refused at spawn there.
        let limits: CageProcessLimits
        if request.microVMProfile == nil {
            limits = processLimits.withRequestedTimeout(timeoutSeconds)
        } else {
            var vm = CageProcessLimits.standard
            vm.timeoutSeconds = timeoutSeconds
            limits = vm
        }
        let sessionID = RuntimeSessionID()
        let runtimeEgress = makeRuntimeEgress(session: sessionID, preferring: warm?.egress)
        if let hook = egressConstructionHookBox.withLock({ $0 }) {
            hook(runtimeEgress.proxy)
        }
        var slot = WorkspaceChildSlot()
        let result: Result<Void, WorkspaceSessionError> = state.withLock { state in
            guard state.close.acceptsRuntime else {
                return .failure(.notAcceptingRuntime(state.close.lifecycle))
            }
            if let preparedID {
                // Re-validated at spawn commit, inside the same critical
                // section as the close check: an invalidation or expiry
                // that lands after dispatch's entry check still fails
                // here. Explicit removal serializes fully against this
                // section; TTL wall-clock expiry during it (~ms) can only
                // delay the inevitable by that section.
                guard preparedLaunches.isUsable(preparedID, now: now) else {
                    return .failure(.unknownPreparedLaunch)
                }
            }
            if let acceptedID {
                // Redemption re-validation at spawn commit, inside the same
                // critical section as the close check and `posix_spawn`: the
                // acceptance must still hold (markers clear only when their
                // outcome is recorded, so this fails only if the ID was
                // never accepted). A close that wins this race fails the
                // launch instead.
                guard preparedLaunches.isAccepted(acceptedID) else {
                    return .failure(.unknownPreparedLaunch)
                }
            }
            if let runningLimit {
                let running = state.children.values.filter { $0.watchFinished == false }.count
                if running >= runningLimit {
                    return .failure(.runtimeLimit)
                }
            }
            let session = RuntimeSession(
                id: sessionID,
                workspaceSessionID: id,
                host: host,
                workspace: original,
                backend: backend,
                startedAt: Date(),
                child: nil
            )
            switch sessionStore.append(session) {
            case .failure(let error):
                return .failure(.apply(error))
            case .success:
                slot.logged = session
            }
            secretBroker?.bind(lease, runtime: session.id.rawValue.uuidString)
            if let cwdVerification {
                // Final cwd re-verification, placed after the session-log
                // append so the append cannot serve as a swap trigger, and
                // immediately before the spawn call. The spawn body
                // verifies once more around `posix_spawn` itself.
                guard verifyLiveCwdIdentity(
                    policyWorkspacePath: cwdVerification.policyWorkspacePath,
                    expected: cwdVerification.expected
                ) else {
                    return .failure(.unknownPreparedLaunch)
                }
            }
            if let executableVerification {
                // M4: final executable re-measurement, adjacent to the
                // spawn call inside the same critical section: a custom
                // binary swapped after preparation still refuses here.
                // Deliberately undifferentiated like the cwd check.
                guard verifyExecutableContentDigest(
                    path: executableVerification.executablePath,
                    expectedSHA256: executableVerification.expectedSHA256,
                    expectedByteCount: executableVerification.expectedByteCount
                ) else {
                    return .failure(.unknownPreparedLaunch)
                }
            }
            switch spawnSeatbeltProcess(
                request,
                workspace: workspace,
                profile: profile,
                boundary: boundary,
                started: session,
                admission: admission,
                egressProxyPort: runtimeEgress.port,
                // T3c+T4 wiring: the owning runtime's credential rides its
                // own proxy URL userinfo (PAT-2-5). Without it the
                // credentialed proxy 407s every request; a nil port still
                // omits proxy variables entirely (fail closed).
                egressProxyCredential: runtimeEgress.credential,
                // A micro-VM guest reaches gateway placeholders only through
                // a relayed port; without placeholders nothing is relayed.
                secretGatewayPort: lease.placeholders.isEmpty ? nil : secretBroker?.gatewayPort,
                host: host,
                stagingAgent: stagingAgent,
                keychain: keychain,
                preparedEnvironment: preparedEnvironment,
                cwdVerification: cwdVerification,
                limits: limits
            ) {
            case .failure(let error):
                return .failure(.apply(error))
            case .success(let live):
                let child = WorkspaceChild(
                    live: live,
                    egressProxy: runtimeEgress.proxy,
                    egressCredential: runtimeEgress.credential
                )
                if register {
                    state.children[live.session.id] = child
                }
                slot.child = child
                return .success(())
            }
        }
        switch result {
        case .failure(let error):
            secretBroker?.revoke(lease)
            // Commit failed: the proxy never attached to a child, so stop it
            // here. Attached children retire through retireUnrecorded, which
            // stops their own.
            runtimeEgress.proxy.stop()
            if slot.child == nil, let session = slot.logged {
                noteRuntimeEnded(session, reason: .spawnFailed)
            }
            return .failure(error)
        case .success:
            guard let child = slot.child else {
                return .failure(.apply(.processSpawnFailed))
            }
            if let definition = agentDefinition {
                // Announce before the resume below: the child image is still
                // stopped, so no request can arrive on an unbound channel.
                guard announceAgentInstance(definition, child: child) else {
                    retireUnrecorded(child)
                    return .failure(.apply(.sessionRecordFailed))
                }
            }
            switch recordProcessGroup(child, lease: lease, request: request) {
            case .failure(let error):
                retireUnrecorded(child)
                return .failure(error)
            case .success:
                return .success(child)
            }
        }
    }

    /// Mints and announces the Agent Instance for a spawned child, and binds
    /// the child's admission channel to it. False refuses the launch.
    ///
    /// The definition comes from the trusted caller, never the workload.
    /// Executable evidence is the weak launch-observed level: RV spawned the
    /// process group but verified neither content nor signing.
    private func announceAgentInstance(
        _ definition: AgentDefinition,
        child: WorkspaceChild
    ) -> Bool {
        let session = child.live.session
        let instance = AgentInstance(
            id: AgentInstanceID(),
            owner: OwnerPrincipal.current(),
            definitionID: definition.id,
            definitionRevision: AgentDefinitionRevision.resolve(definition),
            workspaceSessionID: id,
            runtimeSessionID: session.id,
            executableEvidence: ExecutableEvidence(pid: child.live.pid),
            assurance: .launchObserved,
            groupLeader: RuntimeChildIdentity(pid: child.live.pid),
            workloadProcess: nil,
            parent: nil,
            effectiveAuthority: definition.authorityCeiling,
            delegableAuthority: definition.authorityCeiling,
            mintedAt: Date()
        )
        guard agentInstances.announce(instance) else { return false }
        guard child.live.admission.bindAgentInstance(instance.id, registry: agentInstances) else {
            _ = agentInstances.finishRuntime(session.id, reason: .spawnFailed)
            return false
        }
        return true
    }

    /// Activates the announced instance once the runtime established.
    private func activateRunningInstance(for child: WorkspaceChild) -> Bool {
        let session = child.live.session
        guard let instance = agentInstances.instance(forRuntime: session.id),
            let established = EstablishedRuntimeSession(
                session: session,
                instance: instance,
                establishedAt: Date()
            )
        else {
            return false
        }
        return agentInstances.activate(established) != nil
    }

    private func recordProcessGroup(
        _ child: WorkspaceChild,
        lease: SecretLease,
        request: IsolatedLaunchRequest
    ) -> Result<Void, WorkspaceSessionError> {
        // Request-scoped: a global flag here would fail parallel sibling
        // launches that share this process.
        if request.spawnFault == .register {
            return .failure(.apply(.lifetimeBoundaryFailed))
        }
        guard let fact = ProcessGroupRecovery.capture(pid: child.live.pid) else {
            return .failure(.apply(.lifetimeBoundaryFailed))
        }
        child.provenGroup = fact
        // Before resume: only this runtime (or the box holder it joins) spends the lease.
        secretBroker?.bind(lease, processGroup: fact, joining: request)
        // `approve` rules ask through this runtime's admission channel.
        if let approver = child.live.admission.secretRequestApprover() {
            secretBroker?.bind(lease, approver: approver)
            // Upload asks (4.5) go to the same surface.
            child.egressProxy.bindUploadApprover(approver)
        }
        // Box edge rules (GitHub, publish, AWS) read what leaves on rv's keys.
        secretBroker?.guardEdge(lease, projectRoot: original.rawValue)
        let recorded = lifecycleLog.append(
            WorkspaceLifecycleRecord(
                kind: .runtimeStarted,
                workspace: id.rawValue,
                originalPath: original.rawValue,
                protectedPath: protected.rawValue,
                volumeDevice: boundary.volumeDeviceIdentifier,
                disk: boundary.diskIdentifier,
                runtime: child.live.session.id.rawValue,
                recordedAt: Date(),
                processGroup: Int64(fact.pgid.rawValue),
                processStartSeconds: fact.startSeconds,
                processStartMicroseconds: fact.startMicroseconds
            )
        )
        if case .failure(let error) = recorded {
            return .failure(.apply(error))
        }
        switch resumeAndClaimForeground(child.live) {
        case .failure(let error):
            return .failure(.apply(error))
        case .success:
            return .success(())
        }
    }

    private func retireUnrecorded(_ child: WorkspaceChild) {
        // Cut egress first: the never-established child keeps no proxy.
        child.egressProxy.stop()
        let session = child.live.session
        let pid = child.live.pid
        state.withLock { state in
            state.children[session.id] = nil
        }
        child.live.abandonIfUnwatched()
        if let fact = child.provenGroup {
            _ = ProcessGroupRecovery.terminate(
                RecordedProcessGroup(
                    runtime: session.id.rawValue,
                    pgid: fact.pgid,
                    startSeconds: fact.startSeconds,
                    startMicroseconds: fact.startMicroseconds
                )
            )
        }
        // The staged private home holds credential copies; the watch path
        // removes it on the normal teardown, so the retire path must too.
        // Removal is idempotent if a watcher also fires; a failure is
        // reported, not swallowed.
        child.live.resources?.removeReportingFailure()
        noteRuntimeEnded(session, reason: .spawnFailed)
    }

    private func waitUntilEstablished(
        _ child: WorkspaceChild
    ) -> Result<RunningRuntime, WorkspaceSessionError> {
        let deadline = Date().addingTimeInterval(45)
        while Date() < deadline {
            if blockingWorkIsCancelled() {
                child.stop.request()
                _ = stopOwnedSession(leader: child.live.pid, reap: false)
            }
            if child.live.isEstablished {
                return .success(
                    RunningRuntime(session: child.live.session, capability: child.live.capability)
                )
            }
            if child.watchFinished {
                if child.live.isEstablished {
                    return .success(
                        RunningRuntime(session: child.live.session, capability: child.live.capability)
                    )
                }
                return .failure(.apply(child.live.terminalError ?? .seatbeltNotEstablished))
            }
            usleep(10_000)
        }
        child.stop.request()
        _ = stopOwnedSession(leader: child.live.pid, reap: false)
        _ = waitForChildren([child], seconds: 45)
        return .failure(.apply(child.live.terminalError ?? .seatbeltNotEstablished))
    }

    /// Whether a leader's close failure is cached for replay. See
    /// `WorkspaceCloseState.failureIsTerminal(_:)`.
    static func closeFailureIsTerminal(_ error: WorkspaceSessionError) -> Bool {
        WorkspaceCloseState.failureIsTerminal(error)
    }

    private func finish(publish: Bool) -> Result<Void, WorkspaceSessionError> {
        if state.withLock({ $0.abandoned }) {
            return .failure(.alreadyClosed)
        }
        let role = state.withLock { state -> WorkspaceCloseState.Role in
            let role = state.close.elect(publish: publish)
            if case .lead = role {
                // Prepared launches die with the active workspace. This runs
                // inside the election lock, so a preparation that won the race
                // is dropped here, and any later preparation sees the closed
                // lifecycle and fails: entries can never reappear after close.
                preparedLaunches.invalidateAll()
            }
            return role
        }
        switch role {
        case .finished(let result):
            return result
        case .wait:
            return waitForLeader()
        case .lead(let publish):
            let result = performFinish(publish: publish)
            state.withLock { $0.close.complete(result) }
            return result
        }
    }

    private func performFinish(publish: Bool) -> Result<Void, WorkspaceSessionError> {
        let children = state.withLock { Array($0.children.values) }
        for child in children {
            // Claim cancelled before stop or SIGKILL, mirroring cancel().
            // The watch claims teardown the moment it sees the leader gone
            // (noteDeathObserved) or finishes the reap (noteRuntimeEnded),
            // and that claim is once-only. Signalling first lets the watch
            // journal runtimeEnded for a close that is still in progress.
            // An already-dead runtime keeps the reason the watch recorded;
            // the watch still reaps the process group.
            _ = agentInstances.finishRuntime(child.live.session.id, reason: .cancelled)
            // Each runtime's own proxy stops with the claim (CON-2-4).
            child.egressProxy.stop()
            child.stop.request()
            _ = stopOwnedSession(leader: child.live.pid, reap: false)
        }
        guard waitForChildren(children, seconds: 45) else {
            return .failure(.childTeardownFailed)
        }
        cancelLiveReview()
        secretBroker?.stop()
        if publish {
            state.withLock { $0.publishCount += 1 }
        }
        let restored = publish ? boundary.publishAndRestore() : boundary.discardAndRestore()
        switch restored {
        case .failure(let error):
            if let image = boundary.retainedRejectedImagePath {
                return .failure(.publishRejected(
                    retainedImage: image,
                    reason: boundary.publishOutcome.operatorSummary
                ))
            }
            return .failure(.cleanupFailed(error))
        case .success:
            break
        }
        state.withLock { $0.close.markClosed() }
        let logged = lifecycleLog.append(
            WorkspaceLifecycleRecord(
                kind: .closed,
                workspace: id.rawValue,
                originalPath: original.rawValue,
                protectedPath: protected.rawValue,
                volumeDevice: boundary.volumeDeviceIdentifier,
                disk: boundary.diskIdentifier,
                runtime: nil,
                recordedAt: Date()
            )
        )
        if case .failure(let error) = logged {
            return .failure(.apply(error))
        }
        // Best-effort maintenance: this close just turned one workspace's
        // lines dead. Compaction is threshold-gated (a stat on small files),
        // fail-closed, and never fails the close.
        if let life = lifecycleLog.file {
            _ = WorkspaceLifecycleLog.compactIfNeeded(at: life)
        }
        WorkspaceOwnerRegistry.remove(path: original.rawValue, owner: id.rawValue)
        ownerLock.release()
        if let recordError = state.withLock({ $0.recordError }) {
            return .failure(.apply(recordError))
        }
        return .success(())
    }

    private func waitForLeader() -> Result<Void, WorkspaceSessionError> {
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            let finished = state.withLock { $0.close.waiterOutcome() }
            if let finished {
                return finished
            }
            usleep(10_000)
        }
        return .failure(.cleanupFailed(.workspaceInodeBoundaryFailed))
    }

    private func waitForChildren(_ children: [WorkspaceChild], seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if children.allSatisfy({ $0.watchFinished && $0.isProcessGone }) {
                return true
            }
            usleep(10_000)
        }
        return children.allSatisfy { $0.watchFinished && $0.isProcessGone }
    }

    /// Ends authority the moment the watch observes definitive leader
    /// death — before the reap and group-drain tail. The leader's death is
    /// session death: the watch kills the group next and has already
    /// finished admission, so nothing legitimate can proceed after this
    /// point. Registry-only on purpose: the lifecycle record stays
    /// exactly-once in `noteRuntimeEnded`, and the registry's teardown
    /// claim keeps concurrent revoke/cancel/ended callers to one teardown.
    /// Runs on the watch thread; unknown runtimes are a no-op.
    func noteDeathObserved(_ session: RuntimeSession) {
        _ = agentInstances.finishRuntime(session.id, reason: .runtimeEnded)
        // Cut egress with authority, mirroring cancel(): surviving group
        // members keep no route out under a dead principal while the reap
        // drains. noteRuntimeEnded stops again (idempotent).
        state.withLock { $0.children[session.id]?.egressProxy }?.stop()
    }

    private func noteRuntimeEnded(
        _ session: RuntimeSession,
        reason: AgentRevokeReason = .runtimeEnded,
        endReason: String? = nil
    ) {
        // The watch owns this call when a runtime ends: its proxy stops with
        // it (CON-2-4). Unregistered paths (single runtimes, spawn failures,
        // retired children) find nothing and skip; they stop their own.
        state.withLock { $0.children[session.id]?.egressProxy }?.stop()
        _ = agentInstances.finishRuntime(session.id, reason: reason)
        secretBroker?.revoke(runtime: session.id.rawValue.uuidString)
        // A box VM session left its tree beside the VM's disks: it comes
        // into this workspace's box copy (never the real folder, so only
        // while the box volume is still the one mounted there).
        if let boxConfigDirectory, boundary.remainsEstablished(),
            let layout = BoxVMHomecoming.layout(configDirectory: boxConfigDirectory, workspace: original.rawValue),
            let line = BoxVMHomecoming.bringHome(layout: layout, boxRoot: original.rawValue)
        {
            StderrWriter.write(Data((line + "\n").utf8))
        }
        let recorded = lifecycleLog.append(
            WorkspaceLifecycleRecord(
                kind: .runtimeEnded,
                workspace: id.rawValue,
                originalPath: original.rawValue,
                protectedPath: protected.rawValue,
                volumeDevice: boundary.volumeDeviceIdentifier,
                disk: boundary.diskIdentifier,
                runtime: session.id.rawValue,
                recordedAt: Date(),
                endReason: endReason
            )
        )
        if case .failure(let error) = recorded {
            state.withLock { state in
                if state.recordError == nil {
                    state.recordError = error
                }
            }
        }
    }

    func ownerCredential() -> WorkspaceOwnerCredential? {
        guard let token = ownerLock.token else { return nil }
        return WorkspaceOwnerCredential(
            token: token,
            lockPath: ownerLock.path,
            lockDevice: ownerLock.device,
            lockInode: ownerLock.inode
        )
    }

    /// Drops the oldest finished runtimes until what remains fits in `limit`.
    /// Running runtimes stay. The cap is the control protocol's report bound.
    func pruneFinishedRuntimes(limit: Int) {
        state.withLock { state in
            let entries = state.children.map { id, child in
                RuntimeRetention.Entry(
                    id: id.rawValue,
                    startedAt: child.live.session.startedAt,
                    running: child.watchFinished == false
                        || (child.live.pty?.hasSubscribers ?? false)
                )
            }
            let drop = RuntimeRetention.finishedIDsToDrop(entries, limit: limit)
            guard drop.isEmpty == false else { return }
            for id in state.children.keys where drop.contains(id.rawValue) {
                state.children[id] = nil
            }
        }
    }

    /// Runtimes this workspace owns. No capability, pid, or process group.
    func runtimeFacts() -> [WorkspaceRuntimeFact] {
        let children = state.withLock { Array($0.children.values) }
        return children.map { child in
            let window = child.live.pty?.window()
            let terminal = child.live.pty != nil
            // The exit notice is queued inside the watch, before the watch
            // flag flips (a log append runs between them). A client that
            // received the notice must already see running=false here.
            let exited = child.live.pty?.hasExited == true
            return WorkspaceRuntimeFact(
                id: child.live.session.id.rawValue,
                hookHost: child.live.session.host?.rawValue,
                running: child.watchFinished == false && exited == false,
                terminal: terminal,
                rows: terminal ? window?.rows : nil,
                columns: terminal ? window?.columns : nil,
                inputOwner: child.live.pty?.hasInputOwner ?? false,
                backend: child.live.session.backend, subscribed: child.live.pty?.hasSubscribers ?? false
            )
        }
        .sorted { $0.id.uuidString < $1.id.uuidString }
    }
    /// SIGHUP to a left runtime's leader, as a closed window would (WorkspaceHostSelfEnd).
    func hangUp(_ runtime: UUID) { if let pid = state.withLock({ $0.children[RuntimeSessionID(rawValue: runtime)]?.live.pid }) { kill(pid, SIGHUP) } }
    func subscribeTerminal(
        runtime: UUID,
        client: UUID,
        emit: @escaping @Sendable (TerminalNotice) -> Bool,
        windowNotices: Bool = false,
        replayBatches: Bool = true
    ) -> Result<Void, WorkspaceControlCode> {
        guard let terminal = terminal(runtime) else {
            return .failure(terminalMissing(runtime))
        }
        return terminal.subscribe(client: client, emit: emit, windowNotices: windowNotices, replayBatches: replayBatches)
            .mapError { self.controlCode($0) }
    }

    func activateTerminal(runtime: UUID, client: UUID) {
        terminal(runtime)?.activate(client: client)
    }

    func detachTerminalClient(_ client: UUID) {
        let children = state.withLock { Array($0.children.values) }
        for child in children {
            child.live.pty?.detach(client: client)
        }
    }

    func unsubscribeTerminal(runtime: UUID, client: UUID) -> Result<Void, WorkspaceControlCode> {
        guard let terminal = terminal(runtime) else {
            return .failure(terminalMissing(runtime))
        }
        terminal.detach(client: client)
        return .success(())
    }

    func acquireTerminalInput(runtime: UUID, client: UUID) -> Result<Void, WorkspaceControlCode> {
        guard let terminal = terminal(runtime) else {
            return .failure(terminalMissing(runtime))
        }
        return terminal.acquireInput(client: client).mapError { self.controlCode($0) }
    }

    func releaseTerminalInput(runtime: UUID, client: UUID) -> Result<Void, WorkspaceControlCode> {
        guard let terminal = terminal(runtime) else {
            return .failure(terminalMissing(runtime))
        }
        return terminal.releaseInput(client: client).mapError { self.controlCode($0) }
    }

    func writeTerminal(runtime: UUID, client: UUID, bytes: Data) -> Result<Void, WorkspaceControlCode> {
        guard let terminal = terminal(runtime) else {
            return .failure(terminalMissing(runtime))
        }
        return terminal.writeInput(client: client, bytes: bytes).mapError { self.controlCode($0) }
    }

    func resizeTerminal(
        runtime: UUID,
        client: UUID,
        rows: Int,
        columns: Int
    ) -> Result<Void, WorkspaceControlCode> {
        guard let terminal = terminal(runtime) else {
            return .failure(terminalMissing(runtime))
        }
        return terminal.resize(client: client, rows: rows, columns: columns)
            .mapError { self.controlCode($0) }
    }

    func terminalWindow(runtime: UUID) -> (rows: Int, columns: Int)? {
        terminal(runtime)?.window()
    }

    private func terminal(_ runtime: UUID) -> RuntimeTerminal? {
        let named = RuntimeSessionID(rawValue: runtime)
        return state.withLock { $0.children[named]?.live.pty }
    }

    private func terminalMissing(_ runtime: UUID) -> WorkspaceControlCode {
        let named = RuntimeSessionID(rawValue: runtime)
        let known = state.withLock { $0.children[named] != nil }
        return known ? .terminalUnavailable : .runtimeNotFound
    }

    private func controlCode(_ error: TerminalControlError) -> WorkspaceControlCode {
        switch error {
        case .unavailable: .terminalUnavailable
        case .busy: .terminalBusy
        case .limit: .terminalLimit
        case .invalid: .invalidRequest
        case .prefixCommitted: .terminalPrefixCommitted
        }
    }

    func cancel(runtime rawValue: UUID) -> Result<Void, WorkspaceSessionError> {
        let named = RuntimeSessionID(rawValue: rawValue)
        let known = state.withLock { $0.children[named] != nil }
        guard known else { return .failure(.unknownRuntime(named)) }
        return cancel(named)
    }

    func recordHostStarted(_ host: UUID) -> Bool {
        let recorded = lifecycleLog.append(
            WorkspaceLifecycleRecord(
                kind: .hostStarted,
                workspace: id.rawValue,
                originalPath: original.rawValue,
                protectedPath: protected.rawValue,
                volumeDevice: boundary.volumeDeviceIdentifier,
                disk: boundary.diskIdentifier,
                runtime: nil,
                recordedAt: Date(),
                host: host
            )
        )
        if case .failure = recorded { return false }
        return true
    }

    private func controlFile(of fd: Int32) -> WorkspaceControlFile? {
        var status = stat()
        guard fstat(fd, &status) == 0 else { return nil }
        return WorkspaceControlFile(
            device: UInt64(status.st_dev),
            inode: UInt64(status.st_ino)
        )
    }
    #endif
}

#if os(macOS)
// Method-local outbox for one `launch` call. It never leaves the caller's
// thread: the `withLock` closure that fills it is non-escaping.
private struct WorkspaceChildSlot {
    var child: WorkspaceChild?
    var logged: RuntimeSession?
}

/// Per-runtime egress bundle minted at the spawn seam: the proxy instance,
/// the credential the supervisor mapped to that runtime's grant, and the
/// bound port (nil when the bind failed closed).
private struct RuntimeEgress: Sendable {
    var proxy: EgressProxy
    var credential: EgressProxyCredential
    var port: Int?
}

private func removeSnapshot(_ path: String, device: UInt64, inode: UInt64) -> Bool {
    var status = stat()
    guard path.withCString({ lstat($0, &status) == 0 }) else { return true }
    guard UInt64(status.st_dev) == device, UInt64(status.st_ino) == inode else { return false }
    return path.withCString { unlink($0) == 0 }
}

private func complain(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

/// Which finished runtimes to forget so a report still fits in `limit`.
struct RuntimeRetention: Equatable {
    struct Entry: Equatable {
        var id: UUID
        var startedAt: Date
        var running: Bool
    }

    /// Oldest finished ids that do not fit beside every running entry.
    /// Running entries are never dropped.
    static func finishedIDsToDrop(_ entries: [Entry], limit: Int) -> Set<UUID> {
        let running = entries.filter(\.running).count
        let room = max(0, limit - running)
        let finished = entries.filter { $0.running == false }.sorted { lhs, rhs in
            if lhs.startedAt != rhs.startedAt { return lhs.startedAt < rhs.startedAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        guard finished.count > room else { return [] }
        return Set(finished.prefix(finished.count - room).map(\.id))
    }
}

private final class WorkspaceChild: Sendable {
    let live: LiveSeatbeltChild
    /// This runtime's own credentialed proxy plus the credential the
    /// supervisor mapped to its grant. Stopped with the child (CON-2-4);
    /// never shared, never inherited.
    let egressProxy: EgressProxy
    let egressCredential: EgressProxyCredential
    let stop = RuntimeCancellation()
    /// Start time captured before the group is recorded. Absent when the
    /// kernel identity could not be proved, in which case nothing is signalled.
    private let provenGroupBox = Mutex<ProcessGroupFact?>(nil)

    /// Set once on the launch path, read when retiring an unrecorded child.
    var provenGroup: ProcessGroupFact? {
        get { provenGroupBox.withLock { $0 } }
        set { provenGroupBox.withLock { $0 = newValue } }
    }

    init(
        live: LiveSeatbeltChild,
        egressProxy: EgressProxy,
        egressCredential: EgressProxyCredential
    ) {
        self.live = live
        self.egressProxy = egressProxy
        self.egressCredential = egressCredential
    }

    var watchFinished: Bool {
        live.isWatchFinished
    }

    var isProcessGone: Bool {
        processGroupIsEmpty(live.pid) && processIsGone(live.pid)
    }

    func start(
        _ ended: @escaping @Sendable () -> Void,
        deathObserved: (@Sendable () -> Void)? = nil,
        settled: @escaping @Sendable () -> Void
    ) {
        let child = self
        let thread = Thread {
            // The watch and its teardown read the shared cancel clock
            // through the thread dictionary. Install this runtime's flag
            // so `request` starts that clock here, as on the executor.
            IsolationBlockingWork.markOffPool()
            CooperativeLaunchStop.install(child.stop.launchStopFlag)
            defer {
                CooperativeLaunchStop.uninstall()
                IsolationBlockingWork.clearOffPool()
            }
            _ = watchSeatbeltProcess(child.live, stop: child.stop, onDeathObserved: deathObserved)
            ended()
            child.live.markWatchFinished()
            settled()
        }
        thread.name = "rv-runtime-\(child.live.session.id.rawValue.uuidString)"
        thread.start()
    }
}
#endif
