import Foundation
import RVPolicy

/// `start` on a port the project's warm VM already relays to
/// (``BoxWarmPorts``), else on any free port as before. A port another
/// process listens on is never taken: one it serves on the wildcard
/// address is probed first (``LoopbackProbe``), as SO_REUSEADDR would let
/// the loopback bind succeed over it; otherwise its bind fails and the
/// fresh port is used. A listener already running keeps its port.
extension EgressProxy {
    public func start(preferring port: Int?) -> Result<Int, EgressStartError> {
        if let port, BoxWarmPorts.isUsable(port), LoopbackProbe.isServed(port: port) == false {
            lock.lock()
            requestedPort = port
            lock.unlock()
            let preferred = start()
            lock.lock()
            requestedPort = 0
            lock.unlock()
            if case .success = preferred { return preferred }
        }
        return start()
    }
}

extension SecretGateway {
    public func start(preferring port: Int?) -> Result<Int, EgressStartError> {
        if let port, BoxWarmPorts.isUsable(port), LoopbackProbe.isServed(port: port) == false {
            lock.lock()
            requestedPort = port
            lock.unlock()
            let preferred = start()
            lock.lock()
            requestedPort = 0
            lock.unlock()
            if case .success = preferred { return preferred }
        }
        return start()
    }
}

extension BoxWarmPorts {
    /// The ports recorded for a box-seat launch of rv's agent image (the
    /// project's warm VM), or nil for any other launch.
    static func recorded(_ profile: MicroVMProfile?, _ command: IsolatedCommand) -> BoxWarmPorts? {
        guard let profile, let seat = microVMBoxSeat(profile: profile, command: command),
            let home = HomeDirectory.processEnvironment()["HOME"], home.hasPrefix("/")
        else { return nil }
        return read(layout: BoxProjectVMLayout(stateRoot: MicroVMHelper.stateRoot(home: home), project: seat.id))
    }
}
