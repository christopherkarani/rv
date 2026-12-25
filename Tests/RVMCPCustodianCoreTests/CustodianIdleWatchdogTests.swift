import Foundation
import Testing
@testable import RVMCPCustodianCore

@Suite("MCP custodian idle exit")
struct CustodianIdleWatchdogTests {
    /// An owner prompt can stay open longer than the idle time.
    @Test func neverFiresWhileARequestIsUnderWay() async throws {
        let (fired, continuation) = AsyncStream.makeStream(of: Void.self)
        let watchdog = CustodianIdleWatchdog(interval: .milliseconds(50)) { continuation.yield() }
        #expect(watchdog.beginRequest())
        watchdog.start()
        #expect(watchdog.beginRequest())
        watchdog.endRequest()
        try await Task.sleep(for: .milliseconds(300))
        #expect(watchdog.hasFired == false)
        watchdog.endRequest()
        for await _ in fired { break }
        #expect(watchdog.hasFired)
        // The exit is decided: a late request is refused, not half served.
        #expect(watchdog.beginRequest() == false)
    }
}
