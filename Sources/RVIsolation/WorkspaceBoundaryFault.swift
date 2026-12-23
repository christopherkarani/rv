import Foundation
import Synchronization

/// Which step of making a box's folder disk failed, and whether it ran out
/// of time (22 Dec 2026: under load 85–90, box starts and the isolation
/// suites failed with a bare `workspaceInodeBoundaryFailed`, the same
/// words for a 45-second `hdiutil` timeout as for a refused rename). The
/// error stays one case; this rides beside it for the person and the logs.
struct WorkspaceBoundaryFault: Sendable, Equatable, CustomStringConvertible {
    enum Step: String, Sendable, Equatable {
        case savedTree = "put back an earlier start's saved folder"
        case readFolder = "read the folder"
        case moveAside = "move the folder aside"
        case mountPoint = "make the mount point"
        case imageFolder = "make rv's boxes folder"
        case createImage = "hdiutil create"
        case attachImage = "hdiutil attach"
        case mountImage = "mount_hfs"
        case copyIn = "copy the folder onto the disk"
        case checkDisk = "check the mounted disk"
    }

    var step: Step
    var timedOut: Bool

    /// `hdiutil attach timed out`, `move the folder aside failed`.
    var description: String { "\(step.rawValue) \(timedOut ? "timed out" : "failed")" }
}

/// The first fault noted while ``recording(_:)`` runs, on this thread or
/// task. Outside a recording a note goes nowhere, so the establish code
/// notes freely.
enum WorkspaceBoundaryFaults {
    final class Recorder: Sendable {
        let first = Mutex<WorkspaceBoundaryFault?>(nil)
    }

    @TaskLocal static var recorder: Recorder?

    /// The fault of this process's last failed workspace open: the
    /// workspace host opens one workspace and says why it could not.
    static let lastOpen = Mutex<WorkspaceBoundaryFault?>(nil)

    /// Notes `step`; the first note wins (a later cleanup failure is a
    /// consequence, not the cause).
    static func note(_ step: WorkspaceBoundaryFault.Step, timedOut: Bool = false) {
        recorder?.first.withLock { first in
            if first == nil { first = WorkspaceBoundaryFault(step: step, timedOut: timedOut) }
        }
    }

    /// `body`, a workspace open's establish: a failure's fault is kept in
    /// ``lastOpen`` for the host to say.
    static func recordingOpen<T, E: Error>(_ body: () -> Result<T, E>) -> Result<T, E> {
        let (result, fault) = recording(body)
        if case .failure = result { lastOpen.withLock { $0 = fault } }
        return result
    }

    /// `body`'s result and the first fault it noted.
    static func recording<T>(_ body: () -> T) -> (T, WorkspaceBoundaryFault?) {
        let recorder = Recorder()
        let result = $recorder.withValue(recorder) { body() }
        return (result, recorder.first.withLock { $0 })
    }
}
