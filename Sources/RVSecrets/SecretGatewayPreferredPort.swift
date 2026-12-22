import Foundation
import RVIsolationCore

extension SecretGateway {
    /// `start` on a port the project's warm VM already relays to, else on any
    /// free port as before. A port another process listens on is never taken
    /// (``LoopbackProbe``). A gateway already running keeps its port.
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
