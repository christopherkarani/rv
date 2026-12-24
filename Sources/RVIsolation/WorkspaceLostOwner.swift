#if os(macOS)
import Foundation

/// A workspace blocked as `.ambiguousOwnership`: its owner lock is gone or
/// was rewritten, so rv cannot prove which run owned it (24 Dec 2026,
/// ~/rv_test: a host died without an end, and the box could be neither
/// opened nor closed because every word rv offered refused).
///
/// `abandon` settles it only when the caller read every running box
/// helper and none serves the project (`noHelperRuns`), and only once
/// the lock is free here. Child teardown still proves every recorded
/// process group gone before anything moves, the saved tree goes back,
/// and the volume's image is kept, never unlinked.
extension WorkspaceRecovery {
    static func abandonRefusal(
        _ phase: WorkspaceReconstruction.Phase, noHelperRuns: Bool
    ) -> WorkspaceAbandonRefusal? {
        guard phase == .blocked(.ambiguousOwnership) else { return abandonPhaseRefusal(phase) }
        return noHelperRuns ? nil : .unsafeReason(.ambiguousOwnership)
    }

    /// The owner lock `abandon` holds to the end. A lost owner's missing
    /// lock is made again, so no start opens the folder while it goes back.
    static func abandonLock(path: String, lostOwner: Bool) -> WorkspaceOwnerLock.Acquisition {
        let found = WorkspaceOwnerLock.acquire(path: path, create: false)
        guard lostOwner, case .missing = found else { return found }
        return WorkspaceOwnerLock.acquire(path: path, create: true)
    }
}
#endif
