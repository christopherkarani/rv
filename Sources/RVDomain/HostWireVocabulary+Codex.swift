import Foundation

// MARK: - Codex

/// Codex tool-name vocabulary (codec `tool_name` + adapter tool names).
///
/// Strict admits only `Bash` as shell; loose also admits the lowercase /
/// generic spellings seen in rollout stores. `apply_patch` is Codex's one
/// file tool.
public enum CodexToolName: Sendable, Equatable, Hashable, Codable {
    /// `Bash`: strict + loose shell.
    case bash
    /// `bash`: loose-only shell (legacy spelling).
    case bashLowercase
    /// `shell`: loose-only shell (generic spelling).
    case shell
    /// `local_shell`: loose-only shell (rollout spelling).
    case localShell
    /// `apply_patch`: strict file tool; one call may change many files
    /// (`FileToolAction.patched`).
    case applyPatch
    /// Unknown spelling, carried verbatim. Never matches.
    case other(String)

    public init(wireValue: String) {
        switch wireValue {
        case "Bash":
            self = .bash
        case "bash":
            self = .bashLowercase
        case "shell":
            self = .shell
        case "local_shell":
            self = .localShell
        case "apply_patch":
            self = .applyPatch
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
        case .bash:
            "Bash"
        case .bashLowercase:
            "bash"
        case .shell:
            "shell"
        case .localShell:
            "local_shell"
        case .applyPatch:
            "apply_patch"
        case .other(let raw):
            raw
        }
    }

    public var strictMatch: HostToolMatch {
        switch self {
        case .bash:
            .shell
        case .applyPatch:
            .file(.edit)
        case .bashLowercase, .shell, .localShell, .other:
            .foreign
        }
    }

    public var looseMatch: HostToolMatch {
        switch self {
        case .bash, .bashLowercase, .shell, .localShell:
            .shell
        case .applyPatch, .other:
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

/// Codex hook-event vocabulary (`hook_event_name`).
///
/// Both policies admit `PreToolUse`; the loose side additionally tolerates
/// a missing event, which is adapter flow — not a spelling — and stays put.
public enum CodexEventName: Sendable, Equatable, Hashable, Codable {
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
