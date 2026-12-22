import Foundation
import RVDomain
import RVIsolation
import RVPolicy
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

extension BoxRun {
    /// The agents already in `project`'s box (not stepped away) that this
    /// start couldn't join: a seat no live `rv` claims is one whose window
    /// is gone (``BoxStartFailure/busyBox``).
    static func busyBox(home: String, project: String) -> BoxRefusal? {
        guard let validated = HomeDirectory(validating: home) else { return nil }
        let configDirectory = RVPolicyPaths.configDirectory(home: validated)
        let seats = BoxSharedBox.roster(configDirectory: configDirectory, project: project)?.seats ?? []
        let live = BoxRunNotes(configDirectory: configDirectory).live(in: project).filter { $0.pid != getpid() }
        var claimed = live.map(\.agent)
        var windowless: [String] = []
        for seat in seats where seat.detached == false {
            if let index = claimed.firstIndex(of: seat.agent) { claimed.remove(at: index) } else { windowless.append(seat.agent) }
        }
        return BoxStartFailure.busyBox(windowless: windowless, elsewhere: live.map { ($0.agent, $0.tty) })
    }
}
