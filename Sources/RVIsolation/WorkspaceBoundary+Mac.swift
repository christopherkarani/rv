#if os(macOS)
import Darwin
import Foundation
import RVDomain
import RVIsolationCore

/// Makes a workspace's private copy: a volume mounted over the project. A
/// file with a second name could be written from outside it, so it refuses.
func establishWorkspaceBoundary(
    at workspacePath: String, configurationDirectory _: URL?
) -> Result<any WorkspaceBoundary, IsolationApplyError> {
    if case .failure(let error) = rejectWorkspaceInodeAlias(workspacePath) { return .failure(error) }
    return establishWorkspaceInodeBoundary(at: workspacePath).map { $0 as any WorkspaceBoundary }
}

extension WorkspaceInodeBoundary: WorkspaceBoundary {
    /// The volume is where the project was.
    var boxRoot: String { workspacePath }
    var openingNotice: String? { nil }
    var unlanded: WorkspaceUnlanded { .hostStays }
    /// A Mac has no box that could leave one.
    func programsMayBeLeft() {}

    func isWorkspaceFolder(device: UInt64, inode _: UInt64) -> Bool { device == volumeDeviceIdentifier }

    func maskSecrets(
        mint: BoxCopySecretMask.Mint
    ) -> Result<BoxCopySecretMask.Manifest, BoxCopySecretMask.Refusal> {
        BoxCopySecretMask.maskTree(root: URL(fileURLWithPath: workspacePath), mint: mint)
    }

    func writeSnapshot(to url: URL) -> Result<(device: UInt64, inode: UInt64), IsolationApplyError> {
        WorkspaceRecovery.writeSnapshot(snapshotStamps(), to: url)
    }

    /// `.created` owns recovery now.
    func wasRecorded() { retireOrphanMarker(savedPath: savedPath) }
}

/// Taking a workspace's volume away again. Making it is
/// `establishWorkspaceInodeBoundary`.
extension WorkspaceInodeBoundary {
    /// Returns whether `hdiutil detach` exited 0.
    @discardableResult
    func detachVolume() -> Bool {
        // The session reap and the death poll already consumed this clock
        // when cancel armed it. Adopting it here does not start 7.75s over.
        let clock = CooperativeLaunchStop.adoptCancelClock(DiskImageCancelClock())
        if blockingWorkIsCancelled() || clock.deadline != nil {
            return detachCancelledVolume(clock: clock)
        }
        // Unmount directly first: arbitration-mediated unmounts wedge when
        // the daemon is unresponsive, and then every detach below fails
        // "Resource busy" while the mount leaks.
        unmountDirect(workspacePath, onlySource: diskIdentifier, clock: clock)
        if clock.deadline != nil || blockingWorkIsCancelled() {
            return finishCancelledDetach(clock: clock)
        }
        for _ in 0..<8 {
            if blockingWorkIsCancelled() {
                return finishCancelledDetach(clock: clock)
            }
            let result = runTool(
                ["/usr/bin/hdiutil", "detach", "-force", "-quiet", diskIdentifier],
                honorCancellation: false,
                deadline: 8,
                clock: clock
            )
            // A deadline means diskimagesd is wedged. Further detaches wait
            // out the same wedge and hold the isolation shard until the job
            // cap. A fast nonzero exit is the transient failure the retry is
            // for. Cancellation shares `clock` with the umounts; another
            // full sequence would spend the return bound twice. An in-flight
            // cancel arms that same clock inside the helper, so this return
            // does not start a second 7.75s.
            if clock.deadline != nil || blockingWorkIsCancelled() {
                return DiskImageCancelBudget.preemptCleanupSucceeded(
                    status: result.status,
                    timedOut: result.timedOut
                )
            }
            if result.status == 0 {
                return true
            }
            if result.timedOut {
                return false
            }
            usleep(40_000)
        }
        return false
    }

    /// Cancelled teardown. One clock covers both umounts, the detach, and
    /// every mutex wait. The 45-second default is not used. Force unmount
    /// is the 0.5s slice `cancelledSequenceBudget` already counts, so a
    /// protected holder cannot run out the other teardown's clock.
    /// Returns whether `hdiutil detach` exited 0. A skipped detach is not
    /// success: the caller must not unlink the image.
    private func detachCancelledVolume(clock: DiskImageCancelClock) -> Bool {
        if clock.deadline == nil {
            clock.arm(spentSinceCancel: CooperativeLaunchStop.spentSinceCancel())
        }
        let plainCap = DiskImageCancelBudget.cancelledDetachHelpers().plainUnmount
        unmountDirect(
            workspacePath,
            onlySource: diskIdentifier,
            plainDeadline: min(plainCap, clock.remaining),
            forceDeadline: DiskImageCancelBudget.cancelledForceSlice(remaining: clock.remaining),
            clock: clock
        )
        return finishCancelledDetach(clock: clock)
    }

    private func finishCancelledDetach(clock: DiskImageCancelClock) -> Bool {
        if clock.deadline == nil {
            clock.arm(spentSinceCancel: CooperativeLaunchStop.spentSinceCancel())
        }
        let detachLeft = min(DiskImageCancelBudget.detachCap, clock.remaining)
        guard detachLeft > 0 else { return false }
        let result = runTool(
            ["/usr/bin/hdiutil", "detach", "-force", "-quiet", diskIdentifier],
            honorCancellation: false,
            deadline: detachLeft,
            clock: clock
        )
        return DiskImageCancelBudget.preemptCleanupSucceeded(
            status: result.status,
            timedOut: result.timedOut
        )
    }
}
#endif
