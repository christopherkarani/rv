import Foundation

/// Files under `~/.config/rv` owned by analytics.
public struct AnalyticsPaths: Sendable, Equatable {
    public var configDirectory: URL

    public init(configDirectory: URL) {
        self.configDirectory = configDirectory
    }

    public var configFile: URL {
        configDirectory.appendingPathComponent("config.json", isDirectory: false)
    }

    public var identityFile: URL {
        configDirectory.appendingPathComponent("analytics-id", isDirectory: false)
    }

    public var countersFile: URL {
        configDirectory.appendingPathComponent("analytics-counters.json", isDirectory: false)
    }

    public var installSentFile: URL {
        configDirectory.appendingPathComponent("analytics-install-sent", isDirectory: false)
    }

    public var hostsFile: URL {
        configDirectory.appendingPathComponent("analytics-hosts.json", isDirectory: false)
    }

    /// Marks that `first_stop` was sent; its absence means not yet.
    public var firstStopSentFile: URL {
        configDirectory.appendingPathComponent("analytics-first-stop-sent", isDirectory: false)
    }

    /// Per-command counts the CLI adds to and rvd's daily flush drains
    /// (`AnalyticsCommandCounts`).
    public var commandCountsFile: URL {
        configDirectory.appendingPathComponent("analytics-commands.json", isDirectory: false)
    }

    /// Marks that setup showed the one-line analytics note
    /// (`AnalyticsNotice`); its absence means not yet on this install.
    public var noticeShownFile: URL {
        configDirectory.appendingPathComponent("analytics-notice-shown", isDirectory: false)
    }

    /// Files `rv uninstall` must delete when present (prefs + identity + counters).
    public var uninstallArtifacts: [URL] {
        [configFile, identityFile, countersFile, installSentFile, hostsFile, firstStopSentFile, commandCountsFile,
         noticeShownFile]
    }

    /// Creates paths under `$HOME/.config/rv`. Returns `nil` when `HOME` is unset or empty.
    public static func makeFromEnvironment(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AnalyticsPaths? {
        guard let home = environment["HOME"], home.isEmpty == false else { return nil }
        let url = URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("rv", isDirectory: true)
        return AnalyticsPaths(configDirectory: url)
    }
}
