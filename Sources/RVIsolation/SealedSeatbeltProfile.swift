/// A Seatbelt profile that ends with the workspace control-path deny, and
/// the only profile a launch accepts.
///
/// SBPL is last-match, so a deny holds only while no later rule allows the
/// path again (ISO-06). This type has no `allowing…` method, and its
/// initialiser is private to this file: `denyingWorkspaceControlPaths` is
/// the one way to make one, and nothing can be added to the result.
struct SealedSeatbeltProfile: Sendable, Equatable {
    let source: String
    let workspacePath: String
    /// As ``SeatbeltProfile/isContainedCompilerOutput``: sealing a
    /// hand-built profile does not make it launchable.
    let isContainedCompilerOutput: Bool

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
