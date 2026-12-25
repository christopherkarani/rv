#if os(Linux)
import Foundation
import RVDomain

/// Makes a workspace's private copy: a folder in rv's configuration. Without
/// a configuration folder there is nowhere safe for one.
func establishWorkspaceBoundary(
    at workspacePath: String, configurationDirectory: URL?
) -> Result<any WorkspaceBoundary, IsolationApplyError> {
    guard let configurationDirectory else { return .failure(.workspaceInodeBoundaryFailed) }
    return ProjectCopyBoundary.open(project: workspacePath, configurationDirectory: configurationDirectory)
        .map { $0 as any WorkspaceBoundary }
}

extension WorkspaceHosts {
    /// Nothing is mounted over a project, so nothing can hide one.
    static func unclaimedStrandedMount(over project: String) -> AttachedWorkspaceImage? { nil }
}

/// A Linux workspace has no image to move aside; whoever asks must not
/// delete anything instead.
func retainRejectedImage(_ source: String, device: UInt64?, inode: UInt64?) -> RetainedImage { .left }
#endif
