import Foundation
import RVDomain
import RVEgress
import RVSecrets

extension WorkspaceSessionSupervisor {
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
