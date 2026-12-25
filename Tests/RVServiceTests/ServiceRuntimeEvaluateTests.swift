import Foundation
import Testing
import RVDomain
import RVIPC
import RVPolicy
@testable import RVService

struct ServiceRuntimeEvaluateTests {
    @Test func doctorSnapshotReloadsCatalogAfterLocalEnable() async throws {
        let homeURL = try isolatedHomeDirectory()
        defer { try? FileManager.default.removeItem(at: homeURL) }
        let home = try #require(HomeDirectory(validating: homeURL.path))
        _ = try PacksFacade.disable(home: home, ids: ["core.git"], by: .testOwner)
        let runtime = ServiceRuntime(
            home: home,
            allowOnceDirectory: try isolatedAllowOnceDirectory()
        )
        let before = await runtime.dispatch(IPCRequest(method: .doctorSnapshot))
        guard case .doctorSnapshot(let stale) = before.result else {
            Issue.record("expected doctorSnapshot before enable")
            return
        }
        #expect(stale.packsEnabled.contains(.coreGit) == false)

        _ = try PacksFacade.enable(home: home, ids: ["core.git"])
        let after = await runtime.dispatch(IPCRequest(method: .doctorSnapshot))
        guard case .doctorSnapshot(let fresh) = after.result else {
            Issue.record("expected doctorSnapshot after enable")
            return
        }
        #expect(fresh.packsEnabled.contains(.coreGit))
    }

    @Test func dayOneRequestStillCompilesConfiguredPacks() async throws {
        let homeURL = try isolatedHomeDirectory()
        defer { try? FileManager.default.removeItem(at: homeURL) }
        let home = try #require(HomeDirectory(validating: homeURL.path))
        let runtime = ServiceRuntime(
            home: home,
            allowOnceDirectory: try isolatedAllowOnceDirectory()
        )
        #expect(await runtime.compiledPackIDs == dayOnePackIDs)

        _ = try PacksFacade.enable(home: home, ids: ["database.sqlite"])
        let reply = await runtime.evaluate(
            EvaluationRequest(
                command: ShellCommand(rawValue: "git stash drop"),
                enabledPacks: dayOnePackIDs
            )
        )

        #expect(reply.result.decision == .allow)
        // The owner enabled database.sqlite, so even a day-one request
        // compiles it: callers cannot drop configured packs.
        #expect(await runtime.compiledPackIDs.contains(PackID(unchecked: "database.sqlite")))
    }

    @Test func dispatchEvaluate_disabledCatalogPackStillDeniesResetHard() async throws {
        let homeURL = try isolatedHomeDirectory()
        defer { try? FileManager.default.removeItem(at: homeURL) }
        let home = try #require(HomeDirectory(validating: homeURL.path))
        let runtime = ServiceRuntime(
            home: home,
            allowOnceDirectory: try isolatedAllowOnceDirectory()
        )
        _ = try PacksFacade.disable(home: home, ids: ["core.git"], by: .testOwner)
        let denied = await runtime.dispatch(
            IPCRequest(
                method: .setPackEnabled(SetPackEnabledParams(id: .coreGit, enabled: false))
            )
        )
        #expect(denied.result == .error(.authorizationDenied))
        let reply = await runtime.evaluate(
            EvaluationRequest(
                command: ShellCommand(rawValue: "git reset --hard"),
                enabledPacks: dayOnePackIDs
            )
        )
        guard case .deny(let deny) = reply.result.decision else {
            Issue.record("catalog disable must not change the evaluate set")
            return
        }
        #expect(deny.ruleID.rawValue == "core.git:reset-hard")
    }
}
