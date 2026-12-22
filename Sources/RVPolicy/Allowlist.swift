import Foundation
import RVDomain

public enum AllowlistSelector: Equatable, Sendable {
    case rule(RuleID)
    case exactCommand(MatchingView)
}

public struct AllowlistEntry: Equatable, Sendable {
    public var selector: AllowlistSelector
    public var reason: String
    public var addedAt: Date
    public var expiresAt: Date?
    /// M-07 content digest of the masked payload for `.exactCommand`
    /// entries. Nil for rule entries and legacy rows; see `matches`.
    public var maskedPayloadDigest: ContentPayloadDigest?
    /// B1 content digest of the erased invocation prefix (wrappers,
    /// assignments, argv0 path) for `.exactCommand` entries. Nil for rule
    /// entries and legacy rows; see `matches`.
    public var invocationDigest: ContentPayloadDigest?
    /// `rv unlock CODE --always`: the repository root (absolute) this
    /// exception holds in. It lets the command run only from that folder or
    /// one inside it; a call with no working directory never matches. Nil
    /// holds everywhere, as before.
    public var repo: String?

    public init(
        selector: AllowlistSelector,
        reason: String,
        addedAt: Date,
        expiresAt: Date? = nil,
        maskedPayloadDigest: ContentPayloadDigest? = nil,
        invocationDigest: ContentPayloadDigest? = nil,
        repo: String? = nil
    ) {
        self.selector = selector
        self.reason = reason
        self.addedAt = addedAt
        self.expiresAt = expiresAt
        self.maskedPayloadDigest = maskedPayloadDigest
        self.invocationDigest = invocationDigest
        self.repo = repo
    }

    /// Whether this entry holds for a call made in `cwd`: always, without a
    /// repo; otherwise only in the repo folder or one inside it, compared
    /// path component by path component after `.` and `..` are resolved.
    public func holds(in cwd: WorkingDirectory?) -> Bool {
        guard let repo else { return true }
        guard let cwd else { return false }
        return AllowlistEntry.isInside(cwd.rawValue, folder: repo)
    }

    /// `path` is `folder` or inside it. Both must be absolute.
    public static func isInside(_ path: String, folder: String) -> Bool {
        guard path.hasPrefix("/"), folder.hasPrefix("/") else { return false }
        let inner = components(path)
        let outer = components(folder)
        guard outer.isEmpty == false, inner.count >= outer.count else { return false }
        return Array(inner.prefix(outer.count)) == outer
    }

    private static func components(_ path: String) -> [String] {
        var parts: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": if parts.isEmpty == false { parts.removeLast() }
            default: parts.append(String(part))
            }
        }
        return parts
    }

    public func isActive(at now: Date) -> Bool {
        guard let expiresAt else { return true }
        // Fail-closed boundary, harmonized: live ⟺ expiresAt > now.
        return expiresAt > now
    }
}

public struct AllowlistSnapshot: Equatable, Sendable {
    public var entries: [AllowlistEntry]
    public var blocked: DenylistSnapshot

    public init(entries: [AllowlistEntry], blocked: DenylistSnapshot = .empty) {
        self.entries = entries
        self.blocked = blocked
    }

    public static let empty = AllowlistSnapshot(entries: [])

    public func matches(
        ruleID: RuleID?,
        matchingView: MatchingView,
        now: Date,
        maskedSegments: [String]? = nil,
        invocationPrefix: [String]? = nil,
        cwd: WorkingDirectory? = nil
    ) -> Bool {
        if blocked.matches(matchingView) {
            return false
        }
        return entries.contains { entry in
            guard entry.isActive(at: now) else { return false }
            guard entry.holds(in: cwd) else { return false }
            switch entry.selector {
            case .rule(let allowed):
                return ruleID == allowed
            case .exactCommand(let allowed):
                guard matchingView == allowed else { return false }
                guard payloadMatches(entry: entry, spend: maskedSegments) else { return false }
                return invocationMatches(entry: entry, spend: invocationPrefix)
            }
        }
    }

    /// M-07 exact-command binding. Bound entries require an equal content
    /// digest; legacy (nil-digest) entries keep legacy behavior for
    /// unknown/unmasked spends and fail closed on masked spends, so an
    /// ambiguous stored view can never authorize a hidden payload.
    private func payloadMatches(entry: AllowlistEntry, spend: [String]?) -> Bool {
        guard let digest = entry.maskedPayloadDigest else {
            guard let spend else { return true }
            return spend.isEmpty
        }
        guard let spend else { return false }
        return maskedPayloadContentDigest(spend) == digest
    }

    /// B1 exact-command invocation binding. Same legacy rule as the
    /// payload: bound entries require an equal content digest; legacy
    /// (nil-digest) entries match unknown/bare spends and fail closed on
    /// wrapped spends, so a view-only entry can never authorize an
    /// unreviewed `sudo`/`env`/path/assignment variant.
    private func invocationMatches(entry: AllowlistEntry, spend: [String]?) -> Bool {
        guard let digest = entry.invocationDigest else {
            guard let spend else { return true }
            return spend.isEmpty
        }
        guard let spend else { return false }
        return maskedPayloadContentDigest(spend) == digest
    }
}

public enum AllowlistParseError: Error, Sendable, Equatable {
    case invalidTOML
    case missingReason
    case emptyReason
    case missingSelector
    case bothSelectors
    case invalidRule(String)
    case invalidDate(String)
    /// A `repo` that is not an absolute folder below `/`, or on a rule entry.
    case invalidRepo(String)
    /// A masked-payload or invocation digest that is not 64 lowercase hex.
    case invalidDigest(String)
}

/// Accepts T1 colon form or display slash form; stores canonical `RuleID`.
public func parseAllowlistRuleID(_ text: String) -> RuleID? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if let colon = RuleID(rawValue: trimmed) {
        return colon
    }
    let parts = trimmed.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
    guard parts.count == 2, parts[0].isEmpty == false, parts[1].isEmpty == false else {
        return nil
    }
    return RuleID(rawValue: "\(parts[0]):\(parts[1])")
}

public enum AllowlistTOML {
    public static func parse(_ text: String) throws -> [AllowlistEntry] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [] }
        let blocks = splitAllowBlocks(text)
        if blocks.isEmpty {
            throw AllowlistParseError.invalidTOML
        }
        return try blocks.map(parseBlock)
    }

    public static func render(_ entries: [AllowlistEntry]) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        var parts: [String] = []
        for entry in entries {
            var lines = ["[[allow]]"]
            switch entry.selector {
            case .rule(let ruleID):
                lines.append("rule = \"\(ruleID.rawValue)\"")
            case .exactCommand(let command):
                lines.append("exact_command = \"\(escapeTOMLString(command.rawValue))\"")
            }
            if let digest = entry.maskedPayloadDigest {
                lines.append("payload_digest = \"\(escapeTOMLString(digest.rawValue))\"")
            }
            if let digest = entry.invocationDigest {
                lines.append("invocation_digest = \"\(escapeTOMLString(digest.rawValue))\"")
            }
            if let repo = entry.repo {
                lines.append("repo = \"\(escapeTOMLString(repo))\"")
            }
            lines.append("reason = \"\(escapeTOMLString(entry.reason))\"")
            lines.append("added_at = \"\(formatter.string(from: entry.addedAt))\"")
            if let expiresAt = entry.expiresAt {
                lines.append("expires_at = \"\(formatter.string(from: expiresAt))\"")
            }
            parts.append(lines.joined(separator: "\n"))
        }
        return parts.isEmpty ? "" : parts.joined(separator: "\n\n") + "\n"
    }

    private static func splitAllowBlocks(_ text: String) -> [String] {
        var blocks: [String] = []
        var current: [String] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "[[allow]]" {
                if current.isEmpty == false {
                    blocks.append(current.joined(separator: "\n"))
                }
                current = [line]
                continue
            }
            if current.isEmpty == false {
                current.append(line)
            } else if trimmed.isEmpty == false, trimmed.hasPrefix("#") == false {
                // stray content outside tables
                current = [line]
            }
        }
        if current.isEmpty == false {
            blocks.append(current.joined(separator: "\n"))
        }
        return blocks.filter { $0.contains("[[allow]]") }
    }

    private static func digest(_ text: String) throws(AllowlistParseError) -> ContentPayloadDigest {
        guard let digest = ContentPayloadDigest(rawValue: text) else { throw AllowlistParseError.invalidDigest(text) }
        return digest
    }

    private static func parseBlock(_ block: String) throws -> AllowlistEntry {
        var rule: String?
        var exact: String?
        var reason: String?
        var addedAtRaw: String?
        var expiresAtRaw: String?
        var payloadDigest: String?
        var invocationDigest: String?
        var repo: String?
        for rawLine in block.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line == "[[allow]]" { continue }
            guard let eq = line.firstIndex(of: "=") else { throw AllowlistParseError.invalidTOML }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let value = parseTOMLString(String(line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)))
            switch key {
            case "rule": rule = value
            case "exact_command": exact = value
            case "reason": reason = value
            case "added_at": addedAtRaw = value
            case "expires_at": expiresAtRaw = value
            case "payload_digest": payloadDigest = value
            case "invocation_digest": invocationDigest = value
            case "repo": repo = value
            default:
                throw AllowlistParseError.invalidTOML
            }
        }
        guard let reason else { throw AllowlistParseError.missingReason }
        let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedReason.isEmpty == false else { throw AllowlistParseError.emptyReason }
        let selector: AllowlistSelector
        switch (rule, exact) {
        case (let rule?, nil):
            // A repo scope holds only an exact command.
            if repo != nil { throw AllowlistParseError.invalidRepo(repo ?? "") }
            guard let ruleID = parseAllowlistRuleID(rule) else {
                throw AllowlistParseError.invalidRule(rule)
            }
            selector = .rule(ruleID)
        case (nil, let exact?):
            selector = .exactCommand(MatchingView(exact))
            if let repo, repo.hasPrefix("/") == false || repo == "/" {
                throw AllowlistParseError.invalidRepo(repo)
            }
        case (nil, nil):
            throw AllowlistParseError.missingSelector
        case (.some, .some):
            throw AllowlistParseError.bothSelectors
        }
        let addedAt: Date
        if let addedAtRaw {
            guard let parsed = parseISO8601(addedAtRaw) else {
                throw AllowlistParseError.invalidDate(addedAtRaw)
            }
            addedAt = parsed
        } else {
            addedAt = Date(timeIntervalSince1970: 0)
        }
        let expiresAt: Date?
        if let expiresAtRaw {
            guard let parsed = parseISO8601(expiresAtRaw) else {
                throw AllowlistParseError.invalidDate(expiresAtRaw)
            }
            expiresAt = parsed
        } else {
            expiresAt = nil
        }
        return AllowlistEntry(
            selector: selector,
            reason: trimmedReason,
            addedAt: addedAt,
            expiresAt: expiresAt,
            maskedPayloadDigest: try payloadDigest.map(Self.digest),
            invocationDigest: try invocationDigest.map(Self.digest),
            repo: repo
        )
    }
}

func parseTOMLString(_ raw: String) -> String {
    var text = raw.trimmingCharacters(in: .whitespaces)
    if text.hasPrefix("\""), text.hasSuffix("\""), text.count >= 2 {
        text.removeFirst()
        text.removeLast()
        return text
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }
    return text
}

func escapeTOMLString(_ text: String) -> String {
    text
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
}

/// Policy export text. Quotes and backslashes stay TOML escapes. ESC,
/// U+2028, U+2029, and U+202E are spellings, not raw scalars.
func escapeTOMLDisplayed(_ text: String) -> String {
    var escaped = escapeTOMLString(text)
    let scalars: [(Unicode.Scalar, String)] = [
        ("\u{1B}", "\\u001b"),
        ("\u{2028}", "\\u2028"),
        ("\u{2029}", "\\u2029"),
        ("\u{202E}", "\\u202e"),
    ]
    for (scalar, spelling) in scalars {
        escaped = escaped.replacingOccurrences(of: String(scalar), with: spelling)
    }
    return escaped
}

func parseISO8601(_ text: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    if let date = formatter.date(from: text) { return date }
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.date(from: text)
}
