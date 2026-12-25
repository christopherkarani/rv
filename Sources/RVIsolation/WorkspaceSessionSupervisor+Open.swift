import Foundation
import RVDomain
import RVEgress
import RVSecrets

extension WorkspaceSessionSupervisor {
    /// Open a protected workspace at `workspace`.
    ///
    /// On failure the workspace is not active. The workspace host process is
    /// the only production caller. On Linux it opens only where a box can run
    /// (`LinuxBoxSupport`): nothing is copied for one that can't.
    static func open(
        _ workspace: WorkingDirectory
    ) -> Result<WorkspaceSessionSupervisor, WorkspaceSessionError> {
        #if os(Linux)
        guard LinuxBoxSupport.isOpen(.workspaceRun) else { return .failure(.apply(.containedGuaranteesUnsupported)) }
        #endif
        return open(workspace, lifecycleLog: .production)
    }

    /// Opens a session that keeps all its files beside its lifecycle log. In
    /// production that is `~/.config/rv`; a test that names its own log can't
    /// write there by accident.
    static func open(
        _ workspace: WorkingDirectory,
        lifecycleLog: WorkspaceLifecycleStore,
        runtimeLog: URL? = nil,
        instanceJournal: AgentInstanceJournalStore = .production,
        secretBroker: SecretLaunchBroker? = nil,
        denialRecorder: (@Sendable (EgressProxyDenial) -> Void)? = nil
    ) -> Result<WorkspaceSessionSupervisor, WorkspaceSessionError> {
        open(
            workspace, lifecycleLog: lifecycleLog, runtimeLog: runtimeLog, instanceJournal: instanceJournal,
            secretBroker: secretBroker, reviewConfigDirectory: lifecycleLog.file?.deletingLastPathComponent(),
            denialRecorder: denialRecorder)
    }
}
