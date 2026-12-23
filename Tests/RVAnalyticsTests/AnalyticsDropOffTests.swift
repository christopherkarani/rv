import Foundation
import Testing
@testable import RVAnalytics

/// The drop-off events: names, counts and fixed words only, sent once
/// where once is the rule, and off when the person opted out.
@Suite("Analytics drop-off events")
struct AnalyticsDropOffTests {
    func coordinator(_ root: URL, sink: any AnalyticsSink, enabled: Bool = true) -> AnalyticsCoordinator {
        AnalyticsCoordinator(
            paths: AnalyticsPaths(configDirectory: root),
            preferences: AnalyticsPreferences(isEnabled: enabled),
            identity: AnalyticsIdentity(distinctID: "user-1"),
            sink: sink,
            productVersion: "1.0.0",
            platform: PlatformSnapshot(osVersion: "26.0.0", osBuild: "25A354"))
    }

    @Test func firstStopIsSentOnceAndRemembered() async throws {
        let root = try temporaryConfigRoot()
        let sink = RecordingAnalyticsSink()
        let first = coordinator(root, sink: sink)
        await first.captureFirstStopIfNeeded(rule: "core.git:reset-hard")
        await first.captureFirstStopIfNeeded(rule: "core.git:push-force")
        // A new rvd reads the marker: no second first stop.
        await coordinator(root, sink: sink).captureFirstStopIfNeeded(rule: "core.git:push-force")
        let events = await sink.events
        #expect(events.map(\.event) == ["first_stop"])
        #expect(events[0].properties["rule"] == .string("core.git:reset-hard"))
    }

    @Test func aFailedFirstStopSendTriesAgain() async throws {
        let root = try temporaryConfigRoot()
        await coordinator(root, sink: FailingAnalyticsSink()).captureFirstStopIfNeeded(rule: "core.git:reset-hard")
        let sink = RecordingAnalyticsSink()
        await coordinator(root, sink: sink).captureFirstStopIfNeeded(rule: "core.git:reset-hard")
        #expect(await sink.events.map(\.event) == ["first_stop"])
    }

    @Test func nothingIsSentWhenOff() async throws {
        let root = try temporaryConfigRoot()
        let sink = RecordingAnalyticsSink()
        let off = coordinator(root, sink: sink, enabled: false)
        await off.captureFirstStopIfNeeded(rule: "core.git:reset-hard")
        #expect(await off.capture(.uninstall(daysSinceInstall: 3)) == false)
        #expect(await sink.events.isEmpty)
    }

    @Test func eventPropertiesAreFixedWordsOnly() {
        let box = AnalyticsEvent.boxStart(
            agent: "Claude", result: .failed, wall: "linux", seconds: 12,
            failure: "/Users/ann/secret project")
        #expect(box.name == "box_start")
        #expect(box.properties["agent"] == .string("claude"))
        #expect(box.properties["failure"] == .string("_users_ann_secret_project"))
        #expect(AnalyticsEvent.boxStart(agent: "my-own-agent", result: .ready, wall: nil, seconds: nil, failure: nil)
            .properties["agent"] == .string("other"))
        #expect(AnalyticsWord.safe(String(repeating: "a", count: 200)).count == AnalyticsWord.maxLength)
    }

    @Test func commandCountsDrainIntoDailyActive() async throws {
        let root = try temporaryConfigRoot()
        let paths = AnalyticsPaths(configDirectory: root)
        for name in ["status", "status", "auth_login", "unknown_usage"] {
            AnalyticsCommandCounts.record(name, paths: paths, preferences: .enabledByDefault)
        }
        AnalyticsCommandCounts.record("log", paths: paths, preferences: AnalyticsPreferences(isEnabled: false))
        let sink = RecordingAnalyticsSink()
        await coordinator(root, sink: sink).flushDailyIfNeeded(now: day(2026, 12, 22))
        let daily = try #require(await sink.events.first)
        #expect(daily.properties["cmd_status"] == .int(2))
        #expect(daily.properties["cmd_auth_login"] == .int(1))
        #expect(daily.properties["cmd_unknown_usage"] == .int(1))
        #expect(daily.properties["cmd_log"] == nil)
        #expect(FileManager.default.fileExists(atPath: paths.commandCountsFile.path) == false)
    }

    @Test func countsWaitWhenTheDailySendFails() async throws {
        let root = try temporaryConfigRoot()
        let paths = AnalyticsPaths(configDirectory: root)
        AnalyticsCommandCounts.record("status", paths: paths, preferences: .enabledByDefault)
        await coordinator(root, sink: FailingAnalyticsSink()).flushDailyIfNeeded(now: day(2026, 12, 22))
        AnalyticsCommandCounts.record("status", paths: paths, preferences: .enabledByDefault)
        let sink = RecordingAnalyticsSink()
        await coordinator(root, sink: sink).flushDailyIfNeeded(now: day(2026, 12, 23))
        #expect(await sink.events.first?.properties["cmd_status"] == .int(2))
    }

    @Test(arguments: [
        (["DO_NOT_TRACK": "1"], true), (["DO_NOT_TRACK": "0"], false), (["DO_NOT_TRACK": ""], false),
        (["RV_ANALYTICS": "0"], true), (["RV_ANALYTICS": "off"], true), (["RV_ANALYTICS": "1"], false), ([:], false),
    ])
    func environmentOptOut(_ environment: [String: String], _ optedOut: Bool) {
        #expect(AnalyticsPreferences.optedOut(environment: environment) == optedOut)
    }

    @Test func theInstallersIDIsKeptWhenNoneExists() throws {
        let root = try temporaryConfigRoot()
        let paths = AnalyticsPaths(configDirectory: root)
        let id = "5E1B7B6A-7E0F-4C41-9C61-0A7C1D7C2A11"
        let made = try AnalyticsIdentity.loadOrCreate(in: paths, environment: ["RV_ANALYTICS_ID": id])
        #expect(made.distinctID == id.lowercased())
        // An existing id stays; a malformed one is ignored.
        #expect(try AnalyticsIdentity.loadOrCreate(in: paths, environment: ["RV_ANALYTICS_ID": "x"]).distinctID == id.lowercased())
        let other = try temporaryConfigRoot()
        let fresh = try AnalyticsIdentity.loadOrCreate(
            in: AnalyticsPaths(configDirectory: other), environment: ["RV_ANALYTICS_ID": "/etc/passwd"])
        #expect(UUID(uuidString: fresh.distinctID) != nil)
    }

    @Test func turningItOffInConfigStopsSendsWithoutARestart() async throws {
        let root = try temporaryConfigRoot()
        let sink = RecordingAnalyticsSink()
        let running = coordinator(root, sink: sink)
        await running.recordDecision(.allow)
        try Data(#"{"analytics":{"enabled":false}}"#.utf8)
            .write(to: AnalyticsPaths(configDirectory: root).configFile)
        await running.captureFirstStopIfNeeded(rule: "core.git:reset-hard")
        await running.flushDailyIfNeeded(now: day(2026, 12, 22))
        #expect(await running.capture(.uninstall(daysSinceInstall: 1)) == false)
        #expect(await sink.events.isEmpty)
    }

    @Test func eventsAreSentAsAnonymous() throws {
        let body = try PostHogSink.encodeBatch(
            apiKey: "phc_x", payload: AnalyticsPayload(event: "first_stop", distinctID: "id", properties: [:]))
        let text = String(decoding: body, as: UTF8.self)
        #expect(text.contains(#""$process_person_profile":false"#))
        #expect(text.contains(#""$geoip_disable":true"#))
    }
}
