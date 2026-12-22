#if RV_TEST_OWNER_PRESENCE
import Foundation
import RVIsolation
import Synchronization
import Testing
@testable import RVCLI

/// The stand-ins never reach the owner's own items.
@Suite("Test stand-ins")
struct TestStandInsTests {
    @Test func anyValueTurnsThemOn() {
        #expect(TestStandIns([:]) == nil)
        #expect(TestStandIns([TestStandIns.environmentKey: "shots"])?.name == "rv.test.shots")
        for bad in ["", "Not OK", "../x"] {
            #expect(TestStandIns([TestStandIns.environmentKey: bad])?.name == "rv.test.run", "\(bad)")
        }
    }

    @Test func valuesGoUnderAServiceOfTheirOwn() throws {
        let standIns = try #require(TestStandIns([TestStandIns.environmentKey: "shots"]))
        let kept = Mutex<[String]>([])
        let writer = standIns.writer(SecretKeychainWriter(
            store: { service, account, _ in kept.withLock { $0.append("\(service)/\(account)") }; return true },
            delete: { service, account in kept.withLock { $0.append("-\(service)/\(account)") }; return true }))
        #expect(writer.store(SecretKeychain.service, "K", Data()))
        #expect(writer.delete(SecretKeychain.service, "K"))
        #expect(kept.withLock { $0 } == ["rv.test.shots.rv.secrets/K", "-rv.test.shots.rv.secrets/K"])
    }

    @Test func readsReachOnlyThisRunsItems() throws {
        let standIns = try #require(TestStandIns([TestStandIns.environmentKey: "shots"]))
        let asked = Mutex<[SecretSource]>([])
        let resolver = standIns.resolver(SecretResolver(resolve: { source in
            asked.withLock { $0.append(source) }
            return SecretValue("made-up").map { .success($0) } ?? .failure(.invalidValue("empty"))
        }))
        let release = SecretRelease(resolver: resolver, policy: nil)
        #expect(throws: Never.self) { try release.readSource(.keychain(service: SecretKeychain.service, account: "K"), named: "K").get() }
        #expect(throws: (any Error).self) { try release.readSource(.hostEnvironment(variable: "HOME"), named: "K").get() }
        #expect(asked.withLock { $0 } == [.keychain(service: "rv.test.shots.rv.secrets", account: "K")])
    }
}
#endif
