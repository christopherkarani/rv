import Foundation
import RVAnalytics
import RVDomain
import RVIPC
import RVPolicy
import RVPresentation

protocol InstallAnalyticsCapturing: Sendable {
    func captureInstall(hosts: [String: String])
    /// `uninstall`, sent before rv's files (and its analytics id) go.
    func captureUninstall()
}

struct SilentInstallAnalytics: InstallAnalyticsCapturing {
    func captureInstall(hosts: [String: String]) {}
    func captureUninstall() {}
}

struct BlockingInstallAnalytics: InstallAnalyticsCapturing {
    var timeoutSeconds: Int
    var makeCoordinator: @Sendable () -> AnalyticsCoordinator?

    init(
        timeoutSeconds: Int = 10,
        makeCoordinator: @escaping @Sendable () -> AnalyticsCoordinator?
    ) {
        self.timeoutSeconds = timeoutSeconds
        self.makeCoordinator = makeCoordinator
    }

    static func live(
        home: HomeDirectory,
        environment: [String: String],
        productVersion: String = ProductVersion.semver
    ) -> BlockingInstallAnalytics {
        var environment = environment
        environment["HOME"] = home.rawValue
        let captured = environment
        return BlockingInstallAnalytics {
            AnalyticsBootstrap.makeLive(productVersion: productVersion, environment: captured)
        }
    }

    func captureInstall(hosts: [String: String]) {
        guard let coordinator = makeCoordinator() else { return }
        let group = DispatchGroup()
        group.enter()
        Task {
            await coordinator.captureInstall(hosts: hosts)
            group.leave()
        }
        _ = group.wait(timeout: .now() + .seconds(timeoutSeconds))
    }

    func captureUninstall() {
        guard let coordinator = makeCoordinator() else { return }
        let group = DispatchGroup()
        group.enter()
        Task {
            let days = await coordinator.installedAt.map { Int(Date().timeIntervalSince($0) / 86_400) }
            await coordinator.capture(.uninstall(daysSinceInstall: days))
            group.leave()
        }
        // Uninstall is waiting on this: a short wait, then on without it.
        _ = group.wait(timeout: .now() + .seconds(min(timeoutSeconds, 3)))
    }
}

enum InstallAnalyticsHosts {
    static func from(_ slots: SetupSlotSnapshot) -> [String: String] {
        [
            "grok": status(slots.grok),
            "pi": status(slots.pi),
            "opencode": status(slots.openCode),
            "claude": status(slots.claude),
            "openclaw": status(slots.openClaw),
            "hermes": status(slots.hermes),
            "codex": status(slots.codex),
            "cursor": status(slots.cursor),
            "antigravity": status(slots.antigravity),
            "muse": status(slots.muse),
        ]
    }

    private static func status(_ kind: SetupSlotKind) -> String {
        switch kind {
        case .skipped: "skipped"
        case .wired: "wired"
        case .occupied: "occupied"
        }
    }
}
