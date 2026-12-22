import Foundation

/// How often each rv command ran, by name only (`status`, `auth_login`,
/// `unknown`): which features people use, and where they get lost (a
/// command that fails, a word rv does not know). The CLI adds to
/// `analytics-commands.json`; rvd's daily flush drains it into
/// `daily_active` as `cmd_<name>` counts. Best effort: a count lost to a
/// race between two processes is a count, never a command's text.
public enum AnalyticsCommandCounts {
    /// Most distinct names the file keeps; past it new names count as `other`.
    public static let maxNames = 200

    /// Adds one run of `name`. Does nothing when analytics is off.
    public static func record(_ name: String, paths: AnalyticsPaths, preferences: AnalyticsPreferences) {
        guard preferences.isEnabled else { return }
        var counts = read(paths.commandCountsFile)
        var key = AnalyticsWord.safe(name)
        if counts[key] == nil, counts.count >= maxNames { key = "other" }
        counts[key, default: 0] += 1
        write(counts, to: paths)
    }

    /// The counts waiting in the file, which is removed. Moved aside first,
    /// so a run counted while rvd reads lands in a new file.
    public static func drain(paths: AnalyticsPaths) -> [String: Int] {
        let aside = paths.commandCountsFile.appendingPathExtension("draining")
        try? FileManager.default.removeItem(at: aside)
        guard (try? FileManager.default.moveItem(at: paths.commandCountsFile, to: aside)) != nil else { return [:] }
        defer { try? FileManager.default.removeItem(at: aside) }
        return read(aside)
    }

    public static func merged(_ first: [String: Int], _ second: [String: Int]) -> [String: Int] {
        first.merging(second, uniquingKeysWith: +)
    }

    /// `cmd_<name>` properties for `daily_active`.
    public static func properties(_ counts: [String: Int]) -> [String: AnalyticsPropertyValue] {
        var properties: [String: AnalyticsPropertyValue] = [:]
        for (name, count) in counts where count > 0 {
            let key = "cmd_" + AnalyticsWord.safe(name).map { $0 == "." || $0 == ":" || $0 == "-" ? "_" : $0 }
            properties[String(key)] = .int(count)
        }
        return properties
    }

    static func read(_ file: URL) -> [String: Int] {
        guard let data = FileManager.default.contents(atPath: file.path),
              let counts = try? JSONDecoder().decode([String: Int].self, from: data)
        else { return [:] }
        return counts
    }

    /// Only into a config folder that exists: a command run before
    /// `rv setup` (or after uninstall) leaves nothing behind.
    static func write(_ counts: [String: Int], to paths: AnalyticsPaths) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: paths.configDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              let data = try? JSONEncoder().encode(counts) else { return }
        try? data.write(to: paths.commandCountsFile, options: .atomic)
    }
}
