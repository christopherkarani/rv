#if os(Linux)
import Foundation
import RVDomain

/// The Linux half of a workspace's private copy. rv does not make one yet,
/// so nothing here changes a project, and every call says so by failing.
func establishWorkspaceInodeBoundary(
    at workspacePath: String
) -> Result<WorkspaceInodeBoundary, IsolationApplyError> {
    .failure(.containedGuaranteesUnsupported)
}

extension WorkspaceInodeBoundary {
    /// Nothing is mounted over a project, so nothing was taken away.
    func detachVolume() -> Bool { false }
}

extension WorkspaceHosts {
    /// Nothing is mounted over a project, so nothing can hide one.
    static func unclaimedStrandedMount(over project: String) -> AttachedWorkspaceImage? { nil }
}

/// Linux renames no project out of the way, so no marker says where one went.
func retireOrphanMarker(savedPath: String) {}

/// No image was made, so there is none to move; whoever asks must not
/// delete anything instead.
func retainRejectedImage(_ source: String, device: UInt64?, inode: UInt64?) -> RetainedImage { .left }
#endif
