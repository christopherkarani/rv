#if os(macOS)
import Foundation

/// A stranded rv image mounted over a folder, hiding that folder's own
/// files. A host killed after mounting and before journaling `.created`
/// leaves one with no host and no session record: only the disk scan sees it.
public struct StrandedProjectMount: Sendable, Equatable {
    public var image: AttachedWorkspaceImage
    /// An orphan marker names this image, so the next start detaches it and
    /// puts the project back. Without one nothing records where the
    /// project's files went, and a start refuses.
    public var restoresOnStart: Bool

    public init(image: AttachedWorkspaceImage, restoresOnStart: Bool) {
        self.image = image
        self.restoresOnStart = restoresOnStart
    }
}

extension WorkspaceDiskLeftovers {
    /// Stranded images mounted over a folder that no session record names,
    /// sorted by mount point. Retained ones belong to an unfinished session
    /// that starting the project recovers.
    public var strandedMounts: [AttachedWorkspaceImage] {
        let retainedPaths = Set(retained.map(\.imagePath))
        return stranded.filter { $0.mountPoint != nil && retainedPaths.contains($0.imagePath) == false }
    }

    /// The stranded image mounted over `project`, matched on resolved paths.
    public func strandedMount(over project: String) -> AttachedWorkspaceImage? {
        let wanted = resolvedMountPath(project)
        return strandedMounts.first { $0.mountPoint.map(resolvedMountPath) == wanted }
    }
}

extension WorkspaceHosts {
    /// The stranded image hiding `project`, if any, from `disk`.
    public static func strandedMount(
        over project: String,
        disk: WorkspaceDiskLeftovers = WorkspaceHosts.diskLeftovers()
    ) -> StrandedProjectMount? {
        guard let image = disk.strandedMount(over: project) else { return nil }
        let claimed = orphanMarkerClaims(imagePath: image.imagePath, workspacePath: resolvedMountPath(project))
        return StrandedProjectMount(image: image, restoresOnStart: claimed)
    }

    /// What a start must refuse: a stranded image hiding the project that
    /// no orphan marker claims.
    static func unclaimedStrandedMount(over project: String) -> AttachedWorkspaceImage? {
        guard let mount = strandedMount(over: project), mount.restoresOnStart == false else { return nil }
        return mount.image
    }
}
#endif
