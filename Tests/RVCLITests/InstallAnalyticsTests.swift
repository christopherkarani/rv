import Foundation
import RVAnalytics
import RVPresentation
import Synchronization
import Testing
@testable import RVCLI
import RVDomain

final class RecordingInstallAnalytics: InstallAnalyticsCapturing, Sendable {
    private let box = Mutex<[[String: String]]>([])

    var captures: [[String: String]] { box.withLock { $0 } }

    private let uninstalls = Mutex(0)

    var uninstallCount: Int { uninstalls.withLock { $0 } }

    func captureInstall(hosts: [String: String]) {
        box.withLock { $0.append(hosts) }
    }

    func captureUninstall() {
        uninstalls.withLock { $0 += 1 }
    }
}

@Test func installAnalyticsHosts_mapsSlotKinds() {
    let slots = SetupSlotSnapshot(
        grok: .wired,
        pi: .occupied,
        openCode: .skipped,
        wrote: [.grok]
    )
    #expect(InstallAnalyticsHosts.from(slots) == [
        "grok": "wired",
        "pi": "occupied",
        "opencode": "skipped",
        "claude": "skipped",
        "openclaw": "skipped",
            "hermes": "skipped",
            "codex": "skipped",
            "cursor": "skipped",
            "antigravity": "skipped",
            "muse": "skipped",
        ])
}

@Test func blockingInstallAnalytics_nilCoordinatorReturnsImmediately() {
    let analytics = BlockingInstallAnalytics(timeoutSeconds: 10, makeCoordinator: { nil })
    analytics.captureInstall(hosts: ["grok": "wired"])
}

@Test func setup_recordsInstallAnalyticsWithoutWritingIdentity() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        let analytics = RecordingInstallAnalytics()
        let outcome = SetupRun.setup(
            env(home: home, launchctl: launchctl, installAnalytics: analytics)
        )
        #expect(outcome.exitCode == 0)
        #expect(analytics.captures == [[
            "grok": "wired",
            "pi": "skipped",
            "opencode": "skipped",
            "claude": "skipped",
            "openclaw": "skipped",
            "hermes": "skipped",
            "codex": "skipped",
            "cursor": "skipped",
            "antigravity": "skipped",
            "muse": "skipped",
        ]])
        let paths = AnalyticsPaths(
            configDirectory: URL(fileURLWithPath: layout.configDirectory, isDirectory: true)
        )
        #expect(FileManager.default.fileExists(atPath: paths.identityFile.path) == false)
        #expect(FileManager.default.fileExists(atPath: paths.hostsFile.path) == false)
    }
}
