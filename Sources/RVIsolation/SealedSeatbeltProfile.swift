/// A Seatbelt profile that ends with the workspace control-path deny, and
/// the only profile a launch accepts.
///
/// SBPL is last-match, so a deny holds only while no later rule allows the
/// path again (ISO-06). This type has no `allowing…` method, and only this
/// file can set its fields, so no extension elsewhere can add one:
/// `denyingWorkspaceControlPaths` is the one way to make one.
struct SealedSeatbeltProfile: Sendable, Equatable {
    private(set) var source: String
    private(set) var workspacePath: String
    /// As ``SeatbeltProfile/isContainedCompilerOutput``: sealing a
    /// hand-built profile does not make it launchable.
    private(set) var isContainedCompilerOutput: Bool

    fileprivate init(source: String, workspacePath: String, isContainedCompilerOutput: Bool) {
        self.source = source
        self.workspacePath = workspacePath
        self.isContainedCompilerOutput = isContainedCompilerOutput
    }
}

extension SeatbeltProfile {
    /// Workspace control paths stay unwritable (ISO-06), whatever was
    /// allowed before, operator write-tree grants included. Reads and
    /// execution stay allowed; only writes are denied.
    func denyingWorkspaceControlPaths() -> SealedSeatbeltProfile {
        SealedSeatbeltProfile(
            source: source + "\n" + workspaceControlDenies(workspacePath: workspacePath),
            workspacePath: workspacePath,
            isContainedCompilerOutput: isContainedCompilerOutput
        )
    }
}
