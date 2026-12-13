#if canImport(XPC)
import Darwin
import Foundation
import RVDomain
import RVPolicy
import RVMCP

public enum CustodianProcessError: Error, Sendable, Equatable {
    /// HOME is unset, so the custodian cannot resolve the config
    /// directory its enrollment file lives in. Never trust a client path.
    case homeMissing
}

public enum CustodianProcess {
    public static func run(configuration: CustodianConfiguration) throws {
        guard let home = HomeDirectory.process() else {
            throw CustodianProcessError.homeMissing
        }
        // The custodian resolves the config directory itself, with the
        // same resolver clients use; a client-supplied path is never read.
        let configDirectory = RVPolicyPaths.configDirectory(home: home)
        let handler = CustodianRequestHandler(
            service: MCPCustodianKeyService(
                signing: .custodianKeychain(configDirectory: configDirectory)))
        let slot = Locked<CustodianXPCListener?>(nil)
        let watchdog = CustodianIdleWatchdog(seconds: configuration.idleExitSeconds) {
            slot.value?.stop()
            Darwin.exit(0)
        }
        let listener = CustodianXPCListener(handler: handler, watchdog: watchdog)
        slot.set(listener)
        listener.start()
        Task { await watchdog.ping() }
        RunLoop.main.run()
    }
}
#endif
