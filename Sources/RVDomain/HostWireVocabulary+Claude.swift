import Foundation

// MARK: - Claude

/// Claude tool-name vocabulary (codec `tool_name` + adapter block `name`).
///
/// Strict admits only `Bash` as shell; loose also admits the legacy
/// lowercase / capitalized variants. File tools are the shared
/// `FileToolKind` aliases, delegated — never re-listed — in the parser.
public enum ClaudeToolName: Sendable, Equatable, Hashable, Codable {
    /// `Bash`: strict + loose shell.
    case bash
    /// `bash`: loose-only shell (legacy spelling).
    case bashLowercase
    /// `Shell`: loose-only shell (legacy spelling).
    case shell
    /// `shell`: loose-only shell (legacy spelling).
    case shellLowercase
    /// A shared file-tool alias; canonical spelling in `FileToolKind`.
    case file(FileToolKind)
    /// Unknown spelling, carried verbatim. Never matches.
    case other(String)

    public init(wireValue: String) {
        switch wireValue {
        case "Bash":
            self = .bash
        case "bash":
            self = .bashLowercase
        case "Shell":
            self = .shell
        case "shell":
            self = .shellLowercase
        default:
            if let kind = FileToolKind(toolName: wireValue) {
                self = .file(kind)
            } else {
                self = .other(wireValue)
            }
        }
    }

    public init?(wireValue: String?) {
        guard let wireValue else { return nil }
        self.init(wireValue: wireValue)
    }

    /// Exact wire spelling; `.file` canonicalizes to the ledger name.
    public var wireValue: String {
        switch self {
        case .bash:
            "Bash"
        case .bashLowercase:
            "bash"
        case .shell:
            "Shell"
        case .shellLowercase:
            "shell"
        case .file(let kind):
            kind.ledgerName
        case .other(let raw):
            raw
        }
    }

    public var strictMatch: HostToolMatch {
        switch self {
        case .bash:
            .shell
        case .file(let kind):
            .file(kind)
        case .bashLowercase, .shell, .shellLowercase, .other:
            .foreign
        }
    }

    /// Loose-policy table (scan adapter). The adapter extracts shell
    /// commands only, so file spellings are foreign here.
    public var looseMatch: HostToolMatch {
        switch self {
        case .bash, .bashLowercase, .shell, .shellLowercase:
            .shell
        case .file, .other:
            .foreign
        }
    }

    public func match(policy: HostWirePolicy) -> HostToolMatch {
        switch policy {
        case .strict:
            strictMatch
        case .loose:
            looseMatch
        }
    }

    public init(from decoder: Decoder) throws {
        self.init(wireValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wireValue)
    }
}

/// Claude hook-event vocabulary (`hook_event_name`).
///
/// The loose side has no event gate (the adapter walks `tool_use` blocks),
/// so looseMatch mirrors strict and T3c adopts nothing here.
public enum ClaudeEventName: Sendable, Equatable, Hashable, Codable {
    /// `PreToolUse`: the only admitted event.
    case preToolUse
    /// Unknown spelling, carried verbatim. Never matches.
    case other(String)

    public init(wireValue: String) {
        switch wireValue {
        case "PreToolUse":
            self = .preToolUse
        default:
            self = .other(wireValue)
        }
    }

    public init?(wireValue: String?) {
        guard let wireValue else { return nil }
        self.init(wireValue: wireValue)
    }

    public var wireValue: String {
        switch self {
        case .preToolUse:
            "PreToolUse"
        case .other(let raw):
            raw
        }
    }

    public var strictMatch: Bool {
        switch self {
        case .preToolUse:
            true
        case .other:
            false
        }
    }

    public var looseMatch: Bool {
        switch self {
        case .preToolUse:
            true
        case .other:
            false
        }
    }

    public func match(policy: HostWirePolicy) -> Bool {
        switch policy {
        case .strict:
            strictMatch
        case .loose:
            looseMatch
        }
    }

    public init(from decoder: Decoder) throws {
        self.init(wireValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wireValue)
    }
}
