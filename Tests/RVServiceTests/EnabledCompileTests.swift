import Foundation
import Testing
import RVDomain
import RVIPC
import RVPacks
import RVPolicy
@testable import RVService

struct EnabledCompileTests {
    @Test func dayOneEnabledCompilesDayOnePackIDs() throws {
        let all = try PackRegistry.loadAll()
        #expect(all.count == 89)  // 95 less the six Windows egress packs (removed 18 Dec)
        let session = EvaluateSession(snapshots: all, enabledPacks: dayOnePackIDs)
        #expect(session.compiledPackIDs == dayOnePackIDs)
        #expect(session.corePacksReady)
    }

    @Test func dayOneSessionDeniesResetHardAndAllowsStashDrop() throws {
        let all = try PackRegistry.loadAll()
        let session = EvaluateSession(snapshots: all, enabledPacks: dayOnePackIDs)
        let denied = session.evaluate(
            EvaluationRequest(
                command: ShellCommand(rawValue: "git reset --hard"),
                enabledPacks: dayOnePackIDs
            )
        )
        guard case .deny(let deny) = denied.decision else {
            Issue.record("day-one compile set must deny git reset --hard")
            return
        }
        #expect(deny.ruleID.rawValue == "core.git:reset-hard")

        let allowed = session.evaluate(
            EvaluationRequest(
                command: ShellCommand(rawValue: "git stash drop"),
                enabledPacks: dayOnePackIDs
            )
        )
        #expect(allowed.decision == .allow)
        #expect(allowed.matched?.ruleID.rawValue == "core.git:stash-drop")
    }

    @Test func extraCatalogPackCompilesThreeAndDeniesSqliteDrop() throws {
        let all = try PackRegistry.loadAll()
        let sqlite = PackID(unchecked: "database.sqlite")
        let enabled = (dayOnePackIDs + [sqlite]).sorted { $0.rawValue < $1.rawValue }
        let session = EvaluateSession(snapshots: all, enabledPacks: enabled)
        #expect(session.compiledPackIDs == enabled)

        let result = session.evaluate(
            EvaluationRequest(
                command: ShellCommand(rawValue: "DROP TABLE users"),
                enabledPacks: enabled
            )
        )
        guard case .deny(let deny) = result.decision else {
            Issue.record("compiled sqlite pack must deny DROP TABLE users")
            return
        }
        #expect(deny.ruleID.rawValue == "database.sqlite:drop-table")
    }

    @Test func emptySessionEnabledPacksCompilesNone() throws {
        let all = try PackRegistry.loadAll()
        let session = EvaluateSession(snapshots: all, enabledPacks: [])
        #expect(session.compiledPackIDs.isEmpty)
    }

    @Test func missingAndUncompilableCoreStayIndeterminate() {
        let missing = EvaluateSession.missingCore
        #expect(missing.corePacksReady == false)
        #expect(
            missing.evaluate(
                EvaluationRequest(
                    command: ShellCommand(rawValue: "git reset --hard"),
                    enabledPacks: dayOnePackIDs
                )
            ).decision == .indeterminate(.corePacksUnavailable)
        )

        let broken = EvaluateSession.uncompilableCore
        #expect(broken.corePacksReady == false)
        #expect(
            broken.evaluate(
                EvaluationRequest(
                    command: ShellCommand(rawValue: "git reset --hard"),
                    enabledPacks: dayOnePackIDs
                )
            ).decision == .indeterminate(.corePacksUnavailable)
        )
    }

    @Test func directConfigEditIsPickedUpByWarmRuntimeEvaluate() async throws {
        let home = try temporaryCompileHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        let sqlite = PackID(unchecked: "database.sqlite")
        let runtime = ServiceRuntime(
            home: home,
            allowOnceDirectory: try isolatedAllowOnceDirectory()
        )
        #expect(await runtime.compiledPackIDs == dayOnePackIDs)

        // Production path: `rv packs enable` writes config.toml directly; no
        // XPC notification reaches this warm runtime.
        _ = try PacksFacade.enable(home: home, ids: [sqlite.rawValue])

        let probe = await runtime.dispatch(
            IPCRequest(
                method: .evaluate(
                    EvaluateParams(
                        request: EvaluationRequest(
                            command: ShellCommand(rawValue: "DROP TABLE users"),
                            enabledPacks: dayOnePackIDs + [sqlite]
                        )
                    )
                )
            )
        )
        #expect(probe.result == .error(.authorizationDenied))
        let reply = await runtime.evaluate(
            EvaluationRequest(
                command: ShellCommand(rawValue: "DROP TABLE users"),
                enabledPacks: dayOnePackIDs + [sqlite]
            )
        )
        guard case .deny(let deny) = reply.result.decision else {
            Issue.record("warm runtime must pick up direct config edits; DROP TABLE users must deny")
            return
        }
        #expect(deny.ruleID.rawValue == "database.sqlite:drop-table")
        #expect(
            await runtime.compiledPackIDs
                == (dayOnePackIDs + [sqlite]).sorted { $0.rawValue < $1.rawValue }
        )
    }

    @Test func directConfigEditIsHealedByListPacksCoverageCheck() async throws {
        let home = try temporaryCompileHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        let sqlite = PackID(unchecked: "database.sqlite")
        let runtime = ServiceRuntime(
            home: home,
            allowOnceDirectory: try isolatedAllowOnceDirectory()
        )
        #expect(await runtime.compiledPackIDs == dayOnePackIDs)
        _ = try PacksFacade.enable(home: home, ids: [sqlite.rawValue])

        _ = await runtime.dispatch(IPCRequest(method: .listPacks))

        #expect(
            await runtime.compiledPackIDs
                == (dayOnePackIDs + [sqlite]).sorted { $0.rawValue < $1.rawValue }
        )
    }

    @Test func setPackEnabledGrowsAndShrinksCompiledPackIDs() async throws {
        let home = try temporaryCompileHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        let sqlite = PackID(unchecked: "database.sqlite")
        let runtime = ServiceRuntime(
            home: home,
            allowOnceDirectory: try isolatedAllowOnceDirectory()
        )
        #expect(await runtime.compiledPackIDs == dayOnePackIDs)

        // Step 8: pack mutation over IPC needs an owner ceremony that does
        // not exist yet. Production enables via config file; the warm
        // runtime heals coverage on the next pack-aware call.
        let denied = await runtime.dispatch(
            IPCRequest(method: .setPackEnabled(SetPackEnabledParams(id: sqlite, enabled: true)))
        )
        #expect(denied.result == .error(.authorizationDenied))
        _ = try PacksFacade.enable(home: home, ids: [sqlite.rawValue])
        _ = await runtime.dispatch(IPCRequest(method: .listPacks))
        let afterEnable = await runtime.compiledPackIDs
        #expect(afterEnable == (dayOnePackIDs + [sqlite]).sorted { $0.rawValue < $1.rawValue })

        let reply = await runtime.evaluate(
            EvaluationRequest(
                command: ShellCommand(rawValue: "DROP TABLE users"),
                enabledPacks: dayOnePackIDs + [sqlite]
            )
        )
        guard case .deny(let deny) = reply.result.decision else {
            Issue.record("enabled sqlite must deny DROP TABLE users")
            return
        }
        #expect(deny.ruleID.rawValue == "database.sqlite:drop-table")

        _ = try PacksFacade.disable(home: home, ids: [sqlite.rawValue], by: .testOwner)
        // Warm shrink needs the owner pack-mutation ceremony (not yet
        // built); a fresh runtime compiles the disabled config instead.
        let cold = ServiceRuntime(
            home: home,
            allowOnceDirectory: try isolatedAllowOnceDirectory()
        )
        #expect(await cold.compiledPackIDs == dayOnePackIDs)
    }
}

private func temporaryCompileHome() throws -> HomeDirectory {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-t11-compile-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return try #require(HomeDirectory(validating: url.path))
}
