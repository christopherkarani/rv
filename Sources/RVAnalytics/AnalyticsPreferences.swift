import Foundation
import RVDomain

/// User preference for analytics. Missing key means enabled (opt-out).
public struct AnalyticsPreferences: Sendable, Equatable {
    public var isEnabled: Bool

    public init(isEnabled: Bool) {
        self.isEnabled = isEnabled
    }

    /// Missing config means analytics is on (opt-out, not opt-in).
    public static let enabledByDefault = AnalyticsPreferences(isEnabled: true)

    /// Reads `analytics.enabled` nested (`{"analytics": {"enabled": false}}`)
    /// or in the flat dotted form the README documents
    /// (`{"analytics.enabled": false}`), matching how `guard.mode` is read.
    /// When both forms are present and disagree, the opt-out wins.
    public static func load(from paths: AnalyticsPaths, fileManager: FileManager = .default) -> AnalyticsPreferences {
        load(configData: fileManager.contents(atPath: paths.configFile.path))
    }

    /// The config file's choice, turned off by the environment's opt-out
    /// (`DO_NOT_TRACK=1`, `RV_ANALYTICS=0`), which wins.
    public static func load(
        from paths: AnalyticsPaths, environment: [String: String], fileManager: FileManager = .default
    ) -> AnalyticsPreferences {
        optedOut(environment: environment) ? AnalyticsPreferences(isEnabled: false) : load(from: paths, fileManager: fileManager)
    }

    /// `DO_NOT_TRACK` set to anything but `0` or empty, or `RV_ANALYTICS`
    /// set to `0`, `false`, `off` or `no`.
    public static func optedOut(environment: [String: String]) -> Bool {
        if let value = environment["DO_NOT_TRACK"], value.isEmpty == false, value != "0" { return true }
        if let value = environment["RV_ANALYTICS"]?.lowercased(), ["0", "false", "off", "no"].contains(value) {
            return true
        }
        return false
    }

    /// The preferences in `config.json`'s bytes, read by the caller (nil:
    /// missing or unreadable).
    public static func load(configData data: Data?) -> AnalyticsPreferences {
        guard let data,
              let root = try? JSONDecoder().decode(JSONValue.self, from: data)
        else {
            return .enabledByDefault
        }
        let nested = root["analytics"]?.asObject?["enabled"]?.bool
        let flat = root["analytics.enabled"]?.bool
        if nested == false || flat == false {
            return AnalyticsPreferences(isEnabled: false)
        }
        if nested == true || flat == true {
            return AnalyticsPreferences(isEnabled: true)
        }
        return .enabledByDefault
    }
}
