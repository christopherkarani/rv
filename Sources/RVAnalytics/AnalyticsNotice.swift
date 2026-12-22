import Foundation

/// When setup shows its one-line analytics note (Chris, 2026-12-22: "on
/// install add a note that analytics are anonymized then the command to
/// opt out"): once per install, on the first setup that sends anything,
/// a fresh install or the upgrade that first carries a key. The words are
/// setup's (`SetupScreen.analyticsNote`); this decides when.
public enum AnalyticsNotice: Sendable {
    /// True when analytics would send (this build has a key, nothing opts
    /// out) and this install has not shown the note yet.
    public static func setupNoteDue(paths: AnalyticsPaths, environment: [String: String]) -> Bool {
        guard AnalyticsCredentials.apiKey(environment: environment).isEmpty == false,
              AnalyticsPreferences.load(from: paths, environment: environment).isEnabled
        else { return false }
        return FileManager.default.fileExists(atPath: paths.noticeShownFile.path) == false
    }

    /// Records that the note was shown, so no later setup shows it again.
    public static func markShown(paths: AnalyticsPaths) {
        try? Data("1".utf8).write(to: paths.noticeShownFile, options: .atomic)
    }
}
