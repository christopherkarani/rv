import Foundation

/// What one doctor history event says happened (`rv doctor history`).
public enum DoctorHistoryKind: String, Codable, Equatable, Sendable, CaseIterable {
    /// Something stopped protecting the person (rv's keeper or doctor saw it).
    case broke
    /// rv's keeper put it back on its own.
    case healed
    /// `rv doctor` fixed it after the person's yes.
    case fixedByYou = "fixed-by-you"
    /// The keeper found it and can't fix it alone.
    case needsYou = "needs-you"
}

/// One line of `~/.config/rv/doctor-history.jsonl`: when, what kind, which
/// check, a few plain words and what it cost. Never a command, a key, file
/// contents or a path: `isSafe` refuses anything that could carry one.
public struct DoctorHistoryEvent: Codable, Equatable, Sendable {
    /// Seconds since the epoch.
    public var at: Int64
    public var kind: DoctorHistoryKind
    /// Stable check id (`hook-lost-claude`, `rvd-slow`).
    public var check: String
    /// `Claude Code lost rv's hook · its settings file was rewritten`: the
    /// head, then a grey reason after ` · `.
    public var words: String
    /// `3 commands stopped`, when rv knows.
    public var cost: String?

    public init(at: Int64, kind: DoctorHistoryKind, check: String, words: String, cost: String? = nil) {
        self.at = at
        self.kind = kind
        self.check = check
        self.words = words
        self.cost = cost
    }

    /// The longest words and cost a line may hold.
    public static let maxWordBytes = 160

    /// Closed vocabulary: 1-48 bytes of `[a-z0-9._-]`.
    public static func checkIsSafe(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.isEmpty == false, bytes.count <= 48 else { return false }
        return bytes.allSatisfy { byte in
            (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39)
                || byte == 0x2E || byte == 0x5F || byte == 0x2D
        }
    }

    /// Plain words only: 1-160 bytes, no control character, and none of
    /// `/ ~ \ $ \` < > |`, so no path, home folder or shell text fits.
    public static func wordsAreSafe(_ text: String) -> Bool {
        guard text.isEmpty == false, text.utf8.count <= maxWordBytes else { return false }
        let refused: Set<Character> = ["/", "~", "\\", "$", "`", "<", ">", "|"]
        return text.allSatisfy { character in
            refused.contains(character) == false
                && character.unicodeScalars.allSatisfy { $0.properties.generalCategory != .control }
        }
    }

    /// Every field inside its vocabulary, and a time that isn't negative.
    public var isSafe: Bool {
        at >= 0 && Self.checkIsSafe(check) && Self.wordsAreSafe(words) && (cost.map(Self.wordsAreSafe) ?? true)
    }

    /// `Claude Code lost rv's hook` of `Claude Code lost rv's hook · its
    /// settings file was rewritten`.
    public var head: String {
        words.components(separatedBy: " · ").first ?? words
    }

    /// The grey rest after the head, nil when there is none.
    public var why: String? {
        let parts = words.components(separatedBy: " · ")
        return parts.count > 1 ? parts.dropFirst().joined(separator: " · ") : nil
    }
}
