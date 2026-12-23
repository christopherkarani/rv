import Foundation

/// Whether the next `hdiutil attach`, `create` or `mount_hfs` may start.
///
/// A helper that was stopped can already have handed its disk to
/// diskimagesd, which publishes `/dev/diskN` after the helper is dead. Until
/// that disk is known to be gone a second attach could stack on it, so rv
/// holds the next one. An unmount or detach is never held.
///
/// These types are pure and portable. `DiskImageToolSerialization` owns the
/// one live hold and `applyPreemptCleanup` runs the helpers.
enum DiskHold: Equatable, Sendable {
    case clear
    /// `path` is the image or mount point whose disk may appear. Nil when a
    /// parked unmount or detach is all there is to wait for. `helpers` are
    /// the stopped processes that may still run, oldest first. An unmount
    /// that sticks while an attach is parked joins it and does not replace
    /// it: the attach can publish for as long as it lives.
    case held(path: String?, helpers: [pid_t])

    var helpers: [pid_t] {
        switch self {
        case .clear: []
        case .held(_, let helpers): helpers
        }
    }

    /// The hold after one more helper was cleaned up. `path` is what that
    /// helper could publish, nil for an unmount or a detach, which can never
    /// vouch for somebody else's path. `pid` is 0 when it was reaped, and
    /// `running` is which of `helpers` still run.
    func noting(
        _ cleanup: PreemptCleanupOutcome,
        path newPath: String?,
        pid: pid_t,
        running: [pid_t]
    ) -> DiskHold {
        let heldPath: String? = switch self {
        case .clear: nil
        case .held(let path, _): path
        }
        let waitsForAnother = newPath == nil && heldPath != nil
        if cleanup == .finished, running.isEmpty, waitsForAnother == false { return .clear }
        return .held(path: newPath ?? heldPath, helpers: running + (pid > 1 ? [pid] : []))
    }
}

/// How the cleanup of a stopped helper ended.
enum PreemptCleanupOutcome: Equatable, Sendable {
    /// Nothing of the helper's is left: there was nothing to remove, its
    /// partial image is unlinked, or `hdiutil info` lists other images and
    /// not this one. The caller may run its helper again.
    case finished
    /// The disk is there, or may still appear. Holds the next attach and is
    /// never retried.
    case mayStillAppear(busy: Bool)

    /// A detach or unmount never ends the hold, not even at exit 0:
    /// diskimagesd can still publish the disk the stopped attach handed it.
    /// The next acquire waits and asks again (`ParkedPath.mayClear`).
    static func afterDetach(status: Int32, timedOut: Bool, output: String) -> PreemptCleanupOutcome {
        .mayStillAppear(busy: diskImageDetachIsBusy(status: status, timedOut: timedOut, output: output))
    }
}

/// When a disk-image helper that failed is run once more.
enum DiskHelperRetry {
    /// `hdiutil create` exited nonzero. In time, its partial image is
    /// unlinked and create may run again. A create that timed out may still
    /// be in diskimagesd, so its image is not touched.
    static func afterCreate(timedOut: Bool, unlinkImage: () -> Bool) -> Bool {
        timedOut == false && unlinkImage()
    }

    /// The helper is dead and was cleaned up. One that spent its deadline is
    /// not run again: that would stack a second full deadline.
    static func afterCleanup(
        _ cleanup: PreemptCleanupOutcome,
        preempted: Bool,
        timedOut: Bool,
        status: Int32
    ) -> Bool {
        cleanup == .finished && timedOut == false && (preempted || status != 0)
    }
}

/// What one `hdiutil info` said about the disk a hold waits for.
enum DiskListing: Equatable, Sendable, CaseIterable {
    /// It timed out, failed, or its plist did not parse.
    case noAnswer
    case thisDisk
    /// Parsed. Images are listed and this one is not. A row with no
    /// `image-path` counts as listed.
    case onlyOthers
    /// Parsed. No image is attached at all.
    case empty

    /// `rows` is every entry in the plist, `imagePaths` only rv's own.
    /// hdiutil rarely knows a `mount_hfs` mount point, so for one of those
    /// `onlyOthers` says nothing (`ParkedPath.mountPoint`).
    init(rows: Int, identity: String, imagePaths: [String], mountPoints: [String] = []) {
        let named = diskImageIsWorkspaceImage(identity) ? imagePaths : imagePaths + mountPoints
        if rows == 0 {
            self = .empty
        } else if named.contains(where: { diskImageSamePath($0, identity) }) {
            self = .thisDisk
        } else {
            self = .onlyOthers
        }
    }
}

/// What a `stat` of the held path proved.
enum ParkedPath: Equatable, Sendable {
    /// Gone means `ENOENT`, not any failed `stat`.
    case image(fileGone: Bool)
    case mountPoint(provenUnmounted: Bool)

    init(_ path: String, provenGone: Bool) {
        self = diskImageIsWorkspaceImage(path)
            ? .image(fileGone: provenGone)
            : .mountPoint(provenUnmounted: provenGone)
    }

    /// The `stat`. It can block in diskimagesd, so the caller bounds it.
    static func isProvenGone(_ path: String) -> Bool {
        diskImageIsWorkspaceImage(path)
            ? diskImageSparseFileIsDefinitivelyGone(path)
            : diskImageMountIsNotMounted(path)
    }

    /// The helper is dead. May the next attach start? `waited` is the full
    /// publication wait, after which a disk that is not listed cannot appear.
    ///
    /// Before the wait only an image file that is gone, with nothing attached
    /// anywhere, is enough: with a sibling attached, `ENOENT` can mean that
    /// diskimagesd still holds the file. The kernel's mount table decides for
    /// a mount point, because hdiutil does not see it.
    func mayClear(_ listing: DiskListing, waited: Bool) -> Bool {
        switch (self, listing) {
        case (_, .noAnswer), (_, .thisDisk): false
        case (.image, .onlyOthers): waited
        case (.image(let fileGone), .empty): waited || fileGone
        case (.mountPoint(let provenUnmounted), .onlyOthers),
            (.mountPoint(let provenUnmounted), .empty):
            waited && provenUnmounted
        }
    }
}
