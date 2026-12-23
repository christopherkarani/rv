import Foundation
import Testing
@testable import RVIsolation

/// The rules that decide whether another `hdiutil attach` may start after one
/// was stopped. Every input has a row, so a rule cannot be loosened for one
/// case without a test naming that case.
@Suite struct DiskHoldTests {
    private let image = "/tmp/rv-inode-TOKEN.sparseimage"
    private let mount = "/private/var/folders/ws"

    // MARK: When a hold clears

    private struct Row {
        var path: ParkedPath
        var listing: DiskListing
        /// The only waits after which the next attach may start.
        var clears: [Bool]

        init(_ path: ParkedPath, _ listing: DiskListing, clearsWhenWaited clears: [Bool]) {
            self.path = path
            self.listing = listing
            self.clears = clears
        }
    }

    /// `[]` never clears, `[true]` clears after the full publication wait,
    /// `[true, false]` clears at once.
    private let rows: [Row] = [
        // No answer is not an empty listing, and ENOENT does not make it one.
        Row(.image(fileGone: false), .noAnswer, clearsWhenWaited: []),
        Row(.image(fileGone: true), .noAnswer, clearsWhenWaited: []),
        Row(.mountPoint(provenUnmounted: false), .noAnswer, clearsWhenWaited: []),
        Row(.mountPoint(provenUnmounted: true), .noAnswer, clearsWhenWaited: []),
        // The disk is there.
        Row(.image(fileGone: false), .thisDisk, clearsWhenWaited: []),
        Row(.image(fileGone: true), .thisDisk, clearsWhenWaited: []),
        Row(.mountPoint(provenUnmounted: false), .thisDisk, clearsWhenWaited: []),
        Row(.mountPoint(provenUnmounted: true), .thisDisk, clearsWhenWaited: []),
        // A sibling is attached. Before the wait, ENOENT is not absence:
        // diskimagesd can still hold the file. After it, a leftover sparse
        // file does not wedge every later launch.
        Row(.image(fileGone: false), .onlyOthers, clearsWhenWaited: [true]),
        Row(.image(fileGone: true), .onlyOthers, clearsWhenWaited: [true]),
        Row(.image(fileGone: false), .empty, clearsWhenWaited: [true]),
        Row(.image(fileGone: true), .empty, clearsWhenWaited: [true, false]),
        // hdiutil does not see a `mount_hfs` mount, so the stat has to prove it.
        Row(.mountPoint(provenUnmounted: false), .onlyOthers, clearsWhenWaited: []),
        Row(.mountPoint(provenUnmounted: true), .onlyOthers, clearsWhenWaited: [true]),
        Row(.mountPoint(provenUnmounted: false), .empty, clearsWhenWaited: []),
        Row(.mountPoint(provenUnmounted: true), .empty, clearsWhenWaited: [true]),
    ]

    @Test func everyListingAndStatHasOneAnswer() {
        #expect(rows.count == DiskListing.allCases.count * 4)
        for row in rows {
            for waited in [true, false] {
                #expect(
                    row.path.mayClear(row.listing, waited: waited) == row.clears.contains(waited),
                    "\(row.path) \(row.listing) waited: \(waited)"
                )
            }
        }
    }

    // MARK: What a listing says

    @Test func anEmptyListingAndASiblingListingAreDifferentAnswers() {
        #expect(DiskListing(rows: 0, identity: image, imagePaths: []) == .empty)
        #expect(DiskListing(rows: 1, identity: image, imagePaths: ["/tmp/rv-inode-OTHER.sparseimage"])
            == .onlyOthers)
        // A row with no `image-path` is counted and not named.
        #expect(DiskListing(rows: 1, identity: image, imagePaths: []) == .onlyOthers)
    }

    @Test func theSameImageUnderAnotherAliasIsStillListed() {
        for (ours, listed) in [
            (image, "/private/tmp/rv-inode-TOKEN.sparseimage"),
            ("/var/folders/ab/rv-inode-TOKEN.sparseimage", "/private/var/folders/ab/rv-inode-TOKEN.sparseimage"),
            ("/tmp/link/rv-inode-TOKEN.sparseimage", "/private/var/folders/ab/rv-inode-TOKEN.sparseimage"),
        ] {
            #expect(DiskListing(rows: 1, identity: ours, imagePaths: [listed]) == .thisDisk)
        }
    }

    @Test func aMountPointIsOnlyFoundWhereHdiutilReportsOne() {
        #expect(DiskListing(rows: 2, identity: mount, imagePaths: [image]) == .onlyOthers)
        #expect(DiskListing(rows: 1, identity: mount, imagePaths: [image], mountPoints: [mount]) == .thisDisk)
        // An image is looked up by its file, never by a mount point.
        #expect(DiskListing(rows: 1, identity: image, imagePaths: [], mountPoints: [image]) == .onlyOthers)
    }

    @Test func onlyENOENTProvesAPathIsGone() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-hold-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let present = root.appendingPathComponent("rv-inode-TOKEN.sparseimage")
        try Data("x".utf8).write(to: present)
        #expect(ParkedPath.isProvenGone(present.path) == false)
        #expect(ParkedPath.isProvenGone(root.appendingPathComponent("rv-inode-GONE.sparseimage").path))
        // ENOTDIR: the stat failed, and that is not absence.
        #expect(ParkedPath.isProvenGone(present.path + "/rv-inode-TOKEN.sparseimage") == false)
        #expect(ParkedPath.isProvenGone(present.path + "/mount") == false)
        // A plain folder shares its parent's device, so nothing is mounted.
        #expect(ParkedPath.isProvenGone(root.path))
        #expect(ParkedPath.isProvenGone(root.appendingPathComponent("gone").path))
        #expect(ParkedPath(present.path, provenGone: false) == .image(fileGone: false))
        #expect(ParkedPath(root.path, provenGone: true) == .mountPoint(provenUnmounted: true))
    }

    // MARK: What a cleanup does to the hold

    /// Not at exit 0, not when hdiutil says nothing was attached: diskimagesd
    /// can still publish the disk the stopped attach handed it.
    @Test func aDetachNeverEndsTheHoldByItself() {
        for (status, output, busy) in [
            (0, "", false),
            (1, "hdiutil: detach failed - not currently attached", false),
            (1, "hdiutil: detach failed - No such file or directory", false),
            (1, "hdiutil: detach failed - Resource busy", true),
        ] as [(Int32, String, Bool)] {
            let outcome = PreemptCleanupOutcome.afterDetach(status: status, timedOut: false, output: output)
            #expect(outcome == .mayStillAppear(busy: busy))
            #expect(DiskHold.clear.noting(outcome, path: image, pid: 40, running: [])
                == .held(path: image, helpers: [40]))
        }
    }

    @Test func everyCleanupHasOneNextHold() {
        let other = "/tmp/rv-inode-OTHER.sparseimage"
        let holds: [DiskHold] = [.clear, .held(path: nil, helpers: [7]), .held(path: other, helpers: [7])]
        let outcomes: [PreemptCleanupOutcome] = [
            .finished, .mayStillAppear(busy: false), .mayStillAppear(busy: true),
        ]
        for hold in holds {
            for outcome in outcomes {
                for path in [image, nil] {
                    for pid in [0, 40] as [pid_t] {
                        for running in [[7], []] as [[pid_t]] where running == [] || hold != .clear {
                            let next = hold.noting(outcome, path: path, pid: pid, running: running)
                            // An unmount cannot vouch for a path somebody else parked.
                            let keepsOther = path == nil && hold == .held(path: other, helpers: [7])
                            if outcome == .finished, running == [], keepsOther == false {
                                #expect(next == .clear)
                            } else {
                                #expect(next == .held(
                                    path: path ?? (keepsOther ? other : nil),
                                    helpers: running + (pid == 0 ? [] : [pid])
                                ))
                            }
                        }
                    }
                }
            }
        }
    }

    /// The attach is stuck, then an unmount gets stuck too. The unmount used
    /// to replace the attach, and its exit let a second attach start while
    /// the first could still publish.
    @Test func aStuckUnmountDoesNotReplaceAStuckAttach() {
        let attach = DiskHold.clear.noting(.mayStillAppear(busy: false), path: image, pid: 100, running: [])
        let both = attach.noting(.mayStillAppear(busy: false), path: nil, pid: 200, running: [100])
        #expect(both == .held(path: image, helpers: [100, 200]))
        // The unmount is gone and the attach is not.
        let next = both.noting(.finished, path: nil, pid: 0, running: [100])
        #expect(next == .held(path: image, helpers: [100]))
        #expect(DiskHold.clear.helpers == [])
        #expect(next.helpers == [100])
    }

    // MARK: When a failed helper runs again

    @Test func onlyACreateThatExitedInTimeRunsAgain() {
        for (timedOut, unlinked, again) in [
            (false, true, true), (false, false, false), (true, true, false), (true, false, false),
        ] {
            var asked = false
            #expect(DiskHelperRetry.afterCreate(timedOut: timedOut) {
                asked = true
                return unlinked
            } == again)
            // A create that timed out may still be writing its image.
            #expect(asked == (timedOut == false))
        }
    }

    @Test func aHelperRunsAgainOnlyWhenNothingOfItIsLeft() {
        for cleanup in [.finished, .mayStillAppear(busy: false), .mayStillAppear(busy: true)]
            as [PreemptCleanupOutcome] {
            for preempted in [true, false] {
                for timedOut in [true, false] {
                    for status in [0, 1, -1] as [Int32] {
                        let failedInTime = timedOut == false && (preempted || status != 0)
                        #expect(DiskHelperRetry.afterCleanup(
                            cleanup, preempted: preempted, timedOut: timedOut, status: status
                        ) == (cleanup == .finished && failedInTime))
                    }
                }
            }
        }
    }

    @Test func aPlanNamesThePathItCouldPublish() {
        #expect(PreemptedDiskHelperCleanup.unlinkSparseImage(image).publishedPath == image)
        #expect(PreemptedDiskHelperCleanup.detachImage(image).publishedPath == image)
        #expect(PreemptedDiskHelperCleanup.unmount(mount).publishedPath == mount)
        #expect(PreemptedDiskHelperCleanup.none.publishedPath == nil)
    }
}
