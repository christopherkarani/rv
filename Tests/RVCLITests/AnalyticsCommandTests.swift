import Foundation
import RVAnalytics
import RVHistory
import RVTheme
import Testing
@testable import RVCLI

/// `rv analytics off|on`: the opt-out Chris approved (2026-12-22).
struct AnalyticsCommandTests {
    let key = ["RV_POSTHOG_API_KEY": "phc_testtesttesttesttesttest"]

    /// The owner says yes, or refuses.
    static let approves: AnalyticsRun.OwnerCheck = { _ in OwnerApproval.test }
    static let refuses: AnalyticsRun.OwnerCheck = { summary in
        throw OwnerConfirmation.Refused("\(summary) was not approved (the prompt was cancelled, failed or timed out)")
    }

    func set(_ enabled: Bool, _ world: AnalyticsRun.World, owner: AnalyticsRun.OwnerCheck = approves) async -> SetupOutcome {
        await AnalyticsRun.set(enabled: enabled, world, ink: Ink(colorOffPalette), owner: owner)
    }

    func world(_ environment: [String: String]) throws -> AnalyticsRun.World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-analytics-cmd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return AnalyticsRun.World(configDirectory: root, environment: environment)
    }

    @Test func offWritesTheConfigSwitchAndOnPutsItBack() async throws {
        let world = try world(key)
        let paths = AnalyticsPaths(configDirectory: world.configDirectory)
        #expect(AnalyticsRun.off(world) == nil)
        let off = await set(false, world, owner: Self.refuses)
        #expect(off.exitCode == 0)
        #expect(off.stdout.contains("Analytics off"))
        #expect(AnalyticsPreferences.load(from: paths).isEnabled == false)
        #expect(AnalyticsRun.off(world) == .config)
        #expect(AnalyticsRun.status(world, ink: Ink(colorOffPalette)).stdout.contains("rv analytics on"))
        _ = await set(true, world)
        #expect(AnalyticsPreferences.load(from: paths).isEnabled)
    }

    @Test func onClearsAHandWrittenFlatOff() async throws {
        let world = try world(key)
        let paths = AnalyticsPaths(configDirectory: world.configDirectory)
        try Data(#"{"analytics.enabled": false}"#.utf8).write(to: paths.configFile)
        _ = await set(true, world)
        #expect(AnalyticsPreferences.load(from: paths).isEnabled)
    }

    @Test func statusSaysWhyItIsOff() async throws {
        let tracked = try world(key.merging(["DO_NOT_TRACK": "1"]) { $1 })
        #expect(AnalyticsRun.off(tracked) == .environment("DO_NOT_TRACK"))
        #expect(await set(true, tracked).stdout.contains("stays off"))
        #expect(AnalyticsRun.off(try world([:])) == .noKey)
        let on = AnalyticsRun.status(try world(key), ink: Ink(colorOffPalette)).stdout
        #expect(on.contains("anonymized counts · never commands, paths or keys"))
        #expect(on.contains("rv analytics off"))
    }

    @Test func onWithoutTheOwnerChangesNothing() async throws {
        let world = try world(key)
        let paths = AnalyticsPaths(configDirectory: world.configDirectory)
        #expect(await set(false, world).exitCode == 0)
        let refused = await set(true, world, owner: Self.refuses)
        #expect(refused.exitCode == OwnerConfirmation.refusalExitCode)
        #expect(refused.stdout.isEmpty)
        #expect(refused.stderr.contains("rv analytics on was not approved"))
        #expect(AnalyticsPreferences.load(from: paths).isEnabled == false)
        let events = AuditLedger(configDirectory: world.configDirectory).events(AuditFilter(kinds: ["config.changed"]))
        #expect(events.count == 1)
        #expect(events.last?.detail["direction"] == "tightening")
    }

    @Test func onRecordsTheOwnersYes() async throws {
        let world = try world(key)
        #expect(await set(false, world).exitCode == 0)
        #expect(await set(true, world).exitCode == 0)
        let events = AuditLedger(configDirectory: world.configDirectory).events(AuditFilter(kinds: ["config.changed"]))
        let on = try #require(events.last { $0.detail["new"] == "on" })
        #expect(on.detail["direction"] == "loosening")
        #expect(on.detail["authorized_by"] == OwnerConfirmation.testAuthorization)
    }
}
