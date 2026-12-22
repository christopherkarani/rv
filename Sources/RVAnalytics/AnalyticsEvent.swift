import Foundation

/// The product events rv sends besides `install` and `daily_active`, each
/// with a closed set of properties: names, counts, durations and fixed
/// words. Never command text, paths, project or host names, or anything a
/// person typed. Every string goes through `AnalyticsWord.safe`, so even a
/// caller's mistake cannot put free text on the wire.
public enum AnalyticsEvent: Sendable, Equatable {
    /// The first stop rv made for real on this install (never a doctor or
    /// setup proof): which built-in rule, or `custom` for the owner's own.
    case firstStop(rule: String, minutesSinceInstall: Int?)
    /// One box start through `rv claude|codex|agy|opencode|pi`: whether it
    /// reached Ready, and if not, what stopped it.
    case boxStart(agent: String, result: BoxStartResult, wall: String?, seconds: Int?, failure: String?)
    /// `rv uninstall` ran (sent before rv's files go).
    case uninstall(daysSinceInstall: Int?)

    public enum BoxStartResult: String, Sendable, Equatable {
        /// The agent drew its first screen.
        case ready
        /// rv refused or the box failed before Ready.
        case failed
        /// The person stopped it (Ctrl-C) before Ready.
        case cancelled
    }

    public var name: String {
        switch self {
        case .firstStop: "first_stop"
        case .boxStart: "box_start"
        case .uninstall: "uninstall"
        }
    }

    public var properties: [String: AnalyticsPropertyValue] {
        var properties: [String: AnalyticsPropertyValue] = [:]
        switch self {
        case .firstStop(let rule, let minutes):
            properties["rule"] = .string(AnalyticsWord.safe(rule))
            if let minutes { properties["minutes_since_install"] = .int(max(0, minutes)) }
        case .boxStart(let agent, let result, let wall, let seconds, let failure):
            properties["agent"] = .string(AnalyticsWord.agent(agent))
            properties["result"] = .string(result.rawValue)
            if let wall { properties["wall"] = .string(AnalyticsWord.safe(wall)) }
            if let seconds { properties["seconds"] = .int(max(0, seconds)) }
            if let failure { properties["failure"] = .string(AnalyticsWord.safe(failure)) }
        case .uninstall(let days):
            if let days { properties["days_since_install"] = .int(max(0, days)) }
        }
        return properties
    }
}

/// Words that may go on the wire: lowercase ASCII letters, digits and
/// `. _ : -`, at most 64 characters. Anything else is folded or dropped.
public enum AnalyticsWord {
    public static let maxLength = 64

    public static func safe(_ text: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789._:-")
        let folded = text.lowercased().map { character -> Character in
            allowed.contains(character) ? character : "_"
        }
        let word = String(folded.prefix(maxLength))
        return word.isEmpty ? "unknown" : word
    }

    /// The agents rv boxes, by name; anything else is `other`.
    public static let agents: Set<String> = [
        "claude", "codex", "agy", "antigravity", "opencode", "pi", "gemini", "cursor", "grok", "hermes",
    ]

    public static func agent(_ name: String) -> String {
        let word = safe(name)
        return agents.contains(word) ? word : "other"
    }
}
