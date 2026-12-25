#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVIsolationCore

/// A box that closes while something still runs in its VM.
///
/// What a command wrote is in the VM until its holder hands the tree over,
/// as the command ends (``BoxHomeProof``). Killing rv's side of the run
/// first closed the box without that work, and a box opened right after met
/// the old VM, still on the same disks.
enum BoxVMEnding {
    /// The holder gives its commands three seconds, stops over them after
    /// twenty, and gives its VM thirty to go.
    static let limit: TimeInterval = 55
    /// For a box that opens: whoever started it waits.
    static let openingLimit: TimeInterval = 20

    /// Ends every command in the VM of `project`'s box as a closed terminal
    /// would. Returns once their work waits for ``bringHome(configDirectory:project:to:)``
    /// and the VM is out of the way; false when that took more than `limit`.
    @discardableResult
    static func end(configDirectory: URL?, project: String, limit: TimeInterval = limit) -> Bool {
        guard let configDirectory,
            let layout = BoxVMHomecoming.layout(configDirectory: configDirectory, workspace: project)
        else { return true }
        let deadline = ContinuousClock.now + .seconds(limit)
        var told = false
        while true {
            let roster = BoxSharedBox.roster(configDirectory: configDirectory, project: project)
            if isOutOfTheWay(layout, roster: roster) { return true }
            // Nobody in it: the VM stops already, and a word now would only
            // cut its disks' last writes short.
            if told == false, let roster, roster.seats.isEmpty == false {
                told = kill(roster.holderPID, SIGTERM) == 0
            }
            guard ContinuousClock.now < deadline else { return false }
            usleep(50_000)
        }
    }

    /// What `IsolationApplyError.workspaceUnresolved` says of a VM that did
    /// not go in time.
    static let stillStopping = "vmStopping"

    /// The next box on Linux is another copy of the project, so this one's VM
    /// has to be gone. A Mac's box may end with its last command: the VM
    /// stops behind it, and the next one waits for that itself.
    private static func isOutOfTheWay(_ layout: BoxProjectVMLayout, roster: BoxSeatRoster?) -> Bool {
        #if os(Linux)
        return isHeld(layout) == false
        #else
        return roster?.seats.isEmpty ?? true
        #endif
    }

    /// Whether a holder has the box's VM now: it keeps the lock as long as it
    /// lives. Looking takes the lock for an instant, once nobody has it.
    static func isHeld(_ layout: BoxProjectVMLayout) -> Bool {
        guard let lock = OwnedDescriptor(open(layout.lockFile, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)) else { return false }
        return flock(lock.raw, LOCK_SH | LOCK_NB) != 0 && errno == EWOULDBLOCK
    }

    /// Takes what the VM left into the box's copy. Never into the project
    /// itself, so only while the copy is the one rv made.
    static func bringHome(configDirectory: URL?, project: String, to boundary: any WorkspaceBoundary) {
        guard let configDirectory, boundary.remainsEstablished(),
            let layout = BoxVMHomecoming.layout(configDirectory: configDirectory, workspace: project),
            let line = BoxVMHomecoming.bringHome(layout: layout, boxRoot: boundary.boxRoot)
        else { return }
        StderrWriter.write(Data((line + "\n").utf8))
    }

    /// The box is over, and what it held is in the project or kept for its
    /// owner: the next one starts from the project for every name. Not while
    /// some of its work never left the VM (``BoxVMHomecoming/markLanded(configDirectory:project:)``).
    static func isOver(configDirectory: URL?, project: String) {
        guard let configDirectory else { return }
        BoxVMHomecoming.markLanded(configDirectory: configDirectory, project: project)
    }
}
