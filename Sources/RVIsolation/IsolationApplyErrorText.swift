extension IsolationApplyError: CustomStringConvertible {
    /// One line for logs and CLI errors (`invalid agent command: …`), never
    /// the case name. Payloads are quoted and escaped.
    public var description: String {
        switch self {
        case .backendUnavailable: "no isolation backend is available on this machine"
        case .backendMismatch: "the isolation plan names a different backend than this one"
        case .workspaceMustBeAbsolute: "the workspace must be an absolute path"
        case .workspaceDoesNotExist: "the workspace does not exist"
        case .workspacePathUnresolvable: "the workspace path could not be resolved"
        case .workspacePathUnsafe: "the workspace path is not safe to isolate"
        case .workspaceContainsInodeAlias: "a file in the workspace is a hard link to another file"
        case .workspaceInodeBoundaryFailed: "the workspace filesystem could not keep hard links from reaching outside it"
        case .containedGuaranteesUnsupported: "this backend cannot give the contained guarantees"
        case .profileNotApplicable: "the profile does not apply to this backend"
        case .resourceStagingFailed(let item): "could not stage \(item.debugDescription)"
        case .processSpawnFailed: "the process could not be started"
        case .commandExecutableMustBeAbsolute: "the command must be an absolute path"
        case .commandContainsNUL: "the command contains a NUL byte"
        case .sessionRecordFailed: "the session record could not be written"
        case .seatbeltNotEstablished: "the sandbox was not shown to be in force"
        case .lifetimeBoundaryFailed: "the process group could not be owned"
        case .cancelled: "cancelled"
        case .workspaceUnresolved(let project): "\(project.debugDescription) still has an unresolved protected workspace"
        }
    }
}
