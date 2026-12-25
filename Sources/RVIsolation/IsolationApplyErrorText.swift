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
        case .workspaceUnresolved(let code): Self.unresolvedText(code)
        }
    }

    /// `workspaceUnresolved` carries a code from
    /// `WorkspaceSessionFailure.isolation`: who holds the workspace, or why
    /// recovery stopped (`WorkspaceRecoveryBlock.Reason`).
    private static func unresolvedText(_ code: String) -> String {
        if code == "liveOwner" { return "another rv process holds this project's protected workspace" }
        if code == "recoveryInProgress" { return "this project's protected workspace is still being recovered" }
        if code == BoxVMEnding.stillStopping {
            return "this project's last box has not stopped yet: try again in a minute"
        }
        let why = switch WorkspaceRecoveryBlock.Reason(rawValue: code) {
        case .publicationConflict: "its last changes clash with the project"
        case .missingVolume: "its volume is gone"
        case .ambiguousOwnership: "rv cannot tell which process owned it"
        case .ambiguousSavedTree: "the saved copy of the project does not match its record"
        case .unprovenProcess: "a process from its last session cannot be identified"
        case .unrelatedMount: "another volume is mounted in its place"
        case .tornLog: "its log ends mid-record"
        case .corrupt: "its log is corrupt or unreadable"
        case nil: code.debugDescription
        }
        return "this project's protected workspace could not be recovered: \(why)"
    }
}
