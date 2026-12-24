/// `rv workspace`'s words for a workspace whose owner lock is gone or was
/// rewritten (`WorkspaceLostOwner`, RVIsolation): once no box helper
/// serves the project, abandoning it is safe and keeps every copy.
enum WorkspaceLostOwnerText {
    static let blocked = "recovery blocked: ambiguousOwnership: the workspace's owner lock is gone or was rewritten;"
        + " once no box helper serves this project, 'rv box close' (or 'rv workspace abandon') restores the"
        + " saved tree and keeps the volume as a detached disk image"
}
