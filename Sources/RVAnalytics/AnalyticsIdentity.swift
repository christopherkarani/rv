import Foundation

/// Stable anonymous distinct id for PostHog.
public struct AnalyticsIdentity: Sendable, Equatable {
    public var distinctID: String

    public init(distinctID: String) {
        self.distinctID = distinctID
    }

    public static func loadOrCreate(
        in paths: AnalyticsPaths,
        fileManager: FileManager = .default,
        environment: [String: String] = [:],
        newID: () -> String = { UUID().uuidString.lowercased() }
    ) throws -> AnalyticsIdentity {
        if let existing = fileManager.contents(atPath: paths.identityFile.path),
           let text = String(data: existing, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           text.isEmpty == false
        {
            return AnalyticsIdentity(distinctID: text)
        }
        try fileManager.createDirectory(
            at: paths.configDirectory,
            withIntermediateDirectories: true
        )
        // The installer's id (`RV_ANALYTICS_ID`, a UUID) joins its
        // `install_started` to everything after; anything else is ignored.
        let id = environment["RV_ANALYTICS_ID"].flatMap { UUID(uuidString: $0) }.map { $0.uuidString.lowercased() }
            ?? newID()
        try Data(id.utf8).write(to: paths.identityFile, options: .atomic)
        return AnalyticsIdentity(distinctID: id)
    }
}
