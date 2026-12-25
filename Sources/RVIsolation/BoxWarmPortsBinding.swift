import Foundation
import RVPolicy

extension BoxWarmPorts {
    /// The ports recorded for a box-seat launch of rv's agent image (the
    /// project's warm VM), or nil for any other launch.
    static func recorded(_ profile: MicroVMProfile?, _ command: IsolatedCommand) -> BoxWarmPorts? {
        guard let profile, let seat = microVMBoxSeat(profile: profile, command: command),
            let home = ProcessInfo.processInfo.environment["HOME"], home.hasPrefix("/")
        else { return nil }
        let root = MicroVMHelper.stateRoot(session: HomeDirectory.processConfigDirectory(), home: home, guest: .linux)
        return read(layout: BoxProjectVMLayout(stateRoot: root, project: seat.id))
    }
}
