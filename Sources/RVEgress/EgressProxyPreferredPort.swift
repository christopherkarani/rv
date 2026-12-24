import Foundation
import RVIsolationCore

/// `start` on a port the project's warm VM already relays to
/// (`BoxWarmPorts` in RVIsolation), else on any free port as before. A port another
/// process listens on is never taken: one it serves on the wildcard
/// address is probed first (``LoopbackProbe``), as SO_REUSEADDR would let
/// the loopback bind succeed over it; otherwise its bind fails and the
/// fresh port is used. A listener already running keeps its port.
extension EgressProxy {
    public func start(preferring port: Int?) -> Result<Int, EgressStartError> {
        if let port = LoopbackProbe.free(port) {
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
