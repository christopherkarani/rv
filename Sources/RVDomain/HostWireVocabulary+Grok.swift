import Foundation

// MARK: - Grok

/// Grok tool-name vocabulary (codec `toolName` + adapter `tool_calls[].name`).
///
/// Strict and loose admit the same shell set. File tools are the shared
/// `FileToolKind` aliases, delegated — never re-listed — in the parser.
public enum GrokToolName: Sendable, Equatable, Hashable, Codable {
    /// `run_terminal_command`: strict + loose shell.
    case runTerminalCommand
    /// `run_terminal_cmd`: strict + loose shell.
    case runTerminalCmd
    /// `Bash`: strict + loose shell.
    case bash
    /// A shared file-tool alias; canonical spelling in `FileToolKind`.
    case file(FileToolKind)
    /// Unknown spelling, carried verbatim. Never matches.
    case other(String)

    /// Total parse: known spellings map to cases, all else is carried.
    public init(wireValue: String) {
        switch wireValue {
        case "run_terminal_command":
            self = .runTerminalCommand
        case "run_terminal_cmd":
            self = .runTerminalCmd
        case "Bash":
            self = .bash
        default:
            if let kind = FileToolKind(toolName: wireValue) {
                self = .file(kind)
            } else {
                self = .other(wireValue)
            }
        }
    }

    /// Nil-preserving parse: a missing tool field stays missing (foreign flow).
    public init?(wireValue: String?) {
        guard let wireValue else { return nil }
        self.init(wireValue: wireValue)
    }

    /// Exact wire spelling; `.file` canonicalizes to the ledger name
    /// (`Read` / `Edit` / `Write`).
    public var wireValue: String {
        switch self {
        case .runTerminalCommand:
            "run_terminal_command"
        case .runTerminalCmd:
            "run_terminal_cmd"
        case .bash:
            "Bash"
        case .file(let kind):
            kind.ledgerName
        case .other(let raw):
            raw
        }
    }

    /// Strict-policy table (hook codec).
    public var strictMatch: HostToolMatch {
        switch self {
        case .runTerminalCommand, .runTerminalCmd, .bash:
            .shell
        case .file(let kind):
            .file(kind)
        case .other:
            .foreign
        }
    }

    /// Loose-policy table (scan adapter). The adapter extracts shell
    /// commands only, so file spellings are foreign here.
    public var looseMatch: HostToolMatch {
        switch self {
        case .runTerminalCommand, .runTerminalCmd, .bash:
            .shell
        case .file, .other:
            .foreign
        }
    }

    /// Classifies this tool name under `policy`.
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

/// Grok hook-event vocabulary (`hookEventName`, camelCase envelope).
///
/// The loose side has no event gate (the adapter filters on record shape),
/// so looseMatch mirrors strict and T3c adopts nothing here.
public enum GrokEventName: Sendable, Equatable, Hashable, Codable {
    /// `pre_tool_use`: the only admitted event.
    case preToolUse
    /// Unknown spelling, carried verbatim. Never matches.
    case other(String)

    public init(wireValue: String) {
        switch wireValue {
        case "pre_tool_use":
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
            "pre_tool_use"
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
