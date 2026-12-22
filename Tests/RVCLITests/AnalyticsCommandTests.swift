import Foundation
import RVAnalytics
import RVTheme
import Testing
@testable import RVCLI

/// `rv analytics off|on`: the opt-out Chris approved (2026-12-22).
struct AnalyticsCommandTests {
    let key = ["RV_POSTHOG_API_KEY": "phc_testtesttesttesttesttest"]

    func world(_ environment: [String: String]) throws -> AnalyticsRun.World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-analytics-cmd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return AnalyticsRun.World(configDirectory: root, environment: environment)
    }

    @Test func offWritesTheConfigSwitchAndOnPutsItBack() throws {
        let world = try world(key)
        let paths = AnalyticsPaths(configDirectory: world.configDirectory)
        #expect(AnalyticsRun.off(world) == nil)
        let off = AnalyticsRun.set(enabled: false, world, ink: Ink(colorOffPalette))
        #expect(off.exitCode == 0)
        #expect(off.stdout.contains("Analytics off"))
        #expect(AnalyticsPreferences.load(from: paths).isEnabled == false)
        #expect(AnalyticsRun.off(world) == .config)
        #expect(AnalyticsRun.status(world, ink: Ink(colorOffPalette)).stdout.contains("rv analytics on"))
        _ = AnalyticsRun.set(enabled: true, world, ink: Ink(colorOffPalette))
        #expect(AnalyticsPreferences.load(from: paths).isEnabled)
    }

    @Test func onClearsAHandWrittenFlatOff() throws {
        let world = try world(key)
        let paths = AnalyticsPaths(configDirectory: world.configDirectory)
        try Data(#"{"analytics.enabled": false}"#.utf8).write(to: paths.configFile)
        _ = AnalyticsRun.set(enabled: true, world, ink: Ink(colorOffPalette))
        #expect(AnalyticsPreferences.load(from: paths).isEnabled)
    }

    @Test func statusSaysWhyItIsOff() throws {
        let tracked = try world(key.merging(["DO_NOT_TRACK": "1"]) { $1 })
        #expect(AnalyticsRun.off(tracked) == .environment("DO_NOT_TRACK"))
        #expect(AnalyticsRun.set(enabled: true, tracked, ink: Ink(colorOffPalette)).stdout.contains("stays off"))
        #expect(AnalyticsRun.off(try world([:])) == .noKey)
        let on = AnalyticsRun.status(try world(key), ink: Ink(colorOffPalette)).stdout
        #expect(on.contains("anonymized counts · never commands, paths or keys"))
        #expect(on.contains("rv analytics off"))
    }
}
