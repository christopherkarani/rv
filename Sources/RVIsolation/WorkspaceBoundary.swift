#if os(macOS) || os(Linux)
import Foundation
import RVDomain

/// What a close that did not land leaves its host to do. A host that stays
/// holds the project: the next start waits for it, and gives up.
enum WorkspaceUnlanded {
    /// It has not come to that, or this is a Mac, where the host stays.
    case hostStays
    /// Nothing: the project is as it was, and the box's work is kept.
    case over
    /// Nothing, but the next start has to settle what is in the project.
    case leftToRecovery
}

/// The private copy a workspace's agents work on, and the way back.
///
/// On the Mac it is a disk image mounted over the project, which is out of
/// reach meanwhile (`WorkspaceInodeBoundary`). On Linux it is a folder of
/// rv's own, and the project stays where it is (`ProjectCopyBoundary`).
protocol WorkspaceBoundary: Sendable {
    /// The folder the box's files are in. On the Mac, the project's path.
    var boxRoot: String { get }
    var volumeDeviceIdentifier: UInt64 { get }
    /// The disk that holds the copy; empty for a folder.
    var diskIdentifier: String { get }
    var publishOutcome: WorkspacePublishOutcome { get }
    /// Where a refused publish left the box's work.
    var retainedRejectedImagePath: String? { get }
    /// What a close that did not land leaves its host to do.
    var unlanded: WorkspaceUnlanded { get }
    /// Whether there is nothing left to close.
    var isReleased: Bool { get }

    /// Whether the copy is still the one this boundary made.
    func remainsEstablished() -> Bool
    /// Whether the folder at the project's path, as just read, is the one
    /// this workspace opened (on the Mac, its volume).
    func isWorkspaceFolder(device: UInt64, inode: UInt64) -> Bool
    /// The project's own version of a file, for masking keys.
    func savedFileData(_ relative: String) -> Data?
    /// The folders rv holds open, for telling whether a child got one.
    func heldDescriptors() -> [Int32]
    /// Puts placeholders where the copy holds keys, before anything runs in
    /// it. Refused, the copy must not be used.
    func maskSecrets(
        mint: BoxCopySecretMask.Mint
    ) -> Result<BoxCopySecretMask.Manifest, BoxCopySecretMask.Refusal>
    /// Something to tell the owner about the copy, in one line.
    var openingNotice: String? { get }
    /// Writes what every name was when the workspace opened, for a recovery.
    func writeSnapshot(to url: URL) -> Result<(device: UInt64, inode: UInt64), IsolationApplyError>
    func recoveryIdentity(
        lockPath: String, lockDevice: UInt64, lockInode: UInt64, ownerToken: UUID,
        snapshotPath: String, snapshotDevice: UInt64, snapshotInode: UInt64
    ) -> WorkspaceDurableIdentity
    /// The lifecycle log now says where everything is.
    func wasRecorded()
    /// A program of the box may still run, and write in the copy: nothing of
    /// it lands any more.
    func programsMayBeLeft()
    /// Lands the box's work in the project, then removes the copy.
    func publishAndRestore() -> Result<Void, IsolationApplyError>
    /// Removes the copy; nothing lands.
    func discardAndRestore() -> Result<Void, IsolationApplyError>
}
#endif
