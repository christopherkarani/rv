import Foundation
import RVDomain

public enum DenialPathRedaction {
    /// Replace a home prefix with `~`. Does not invent a home.
    public static func redact(_ path: String, home: HomePath?) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let home else { return trimmed }
        let homePath = home.rawValue
        if trimmed == homePath { return "~" }
        if trimmed.hasPrefix(homePath + "/") {
            return "~" + trimmed.dropFirst(homePath.count)
        }
        // The whole word only: `$HOMEBREW_PREFIX` is another variable.
        for home in ["$HOME", "${HOME}"] where trimmed == home || trimmed.hasPrefix(home + "/") {
            return "~" + trimmed.dropFirst(home.count)
        }
        return trimmed
    }
}
