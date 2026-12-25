#if os(macOS)
public enum WorkspaceHostFailure: Error, Sendable, Equatable {
    case unsupported
    case projectUnusable
    case homeDirectory
    case hostBinaryMissing
    case spawnFailed
    case recoveryBlocked(WorkspaceRecoveryBlock)
    case endpointUnavailable
    /// The startup bound passed; this call launched no host that still runs.
    case timedOut
    /// The startup bound passed and the host this call launched was stopped.
    case timedOutAndStopped
    /// The host published a live endpoint but did not answer on it within
    /// `WorkspaceHosts.readinessTimeout`.
    case notAnswering
    /// The overall timeout came while the host this call spawned was still
    /// mounting or recovering. It keeps running in the background.
    case stillStarting
    /// The host quit before it was ready: its exit code, and the last
    /// lines it wrote, when rv could read them (``WorkspaceHostSaid``).
    case hostExited(Int32, said: String? = nil)
    case control(WorkspaceClientFailure)
    /// A stranded rv image with no host or record is mounted over the project.
    case strandedMount(AttachedWorkspaceImage)
}

public enum WorkspaceHostExit {
    public static let closed: Int32 = 0
    public static let failed: Int32 = 1
    public static let unsupported: Int32 = 2
    public static let liveOwner: Int32 = 75
    public static let recoveryBlocked: Int32 = 76
    /// Making the folder's disk ran out of time: the start tries once more.
    public static let diskTimedOut: Int32 = 77
}
#endif
