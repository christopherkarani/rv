import Foundation

// MARK: - Cursor

/// Cursor tool-name vocabulary (codec `tool_name` + adapter tool names).
///
/// Strict admits `Shell` / `Bash` (under `preToolUse`); loose also admits
/// the lowercase variants. File tools are the shared `FileToolKind`
/// aliases, delegated — never re-listed — in the parser.
public enum CursorToolName: Sendable, Equatable, Hashable, Codable {
    /// `Shell`: strict + loose shell.
    case shell
    /// `Bash`: strict + loose shell.
    case bash
    /// `shell`: loose-only shell (legacy spelling).
    case shellLowercase
    /// `bash`: loose-only shell (legacy spelling).
    case bashLowercase
    /// A shared file-tool alias; canonical spelling in `FileToolKind`.
    case file(FileToolKind)
    /// Unknown spelling, carried verbatim. Never matches.
    case other(String)

    public init(wireValue: String) {
        switch wireValue {
        case "Shell":
            self = .shell
        case "Bash":
            self = .bash
        case "shell":
            self = .shellLowercase
        case "bash":
            self = .bashLowercase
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
        case .shell:
            "Shell"
        case .bash:
            "Bash"
        case .shellLowercase:
            "shell"
        case .bashLowercase:
            "bash"
        case .file(let kind):
            kind.ledgerName
        case .other(let raw):
            raw
        }
    }

    public var strictMatch: HostToolMatch {
        switch self {
        case .shell, .bash:
            .shell
        case .file(let kind):
            .file(kind)
        case .shellLowercase, .bashLowercase, .other:
            .foreign
        }
    }

    /// Loose-policy table (scan adapter). The adapter extracts shell
    /// commands only, so file spellings are foreign here.
    public var looseMatch: HostToolMatch {
        switch self {
        case .shell, .bash, .shellLowercase, .bashLowercase:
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

/// Cursor hook-event vocabulary (`hook_event_name`).
///
/// The empty / missing event (shell by default) is consumer flow, not a
/// spelling: it stays in the codec and adapter. `PreToolUse` (capitalized)
/// appears only on the loose side.
public enum CursorEventName: Sendable, Equatable, Hashable, Codable {
    /// `beforeShellExecution`: strict + loose shell event.
    case beforeShellExecution
    /// `preToolUse`: strict + loose tool-dispatch event.
    case preToolUse
    /// `beforeReadFile`: strict-only blocking read event (`file_path`).
    case beforeReadFile
    /// `PreToolUse`: loose-only spelling (capitalized variant).
    case preToolUseCapitalized
    /// Unknown spelling, carried verbatim. Never matches.
    case other(String)

    public init(wireValue: String) {
        switch wireValue {
        case "beforeShellExecution":
            self = .beforeShellExecution
        case "preToolUse":
            self = .preToolUse
        case "beforeReadFile":
            self = .beforeReadFile
        case "PreToolUse":
            self = .preToolUseCapitalized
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
        case .beforeShellExecution:
            "beforeShellExecution"
        case .preToolUse:
            "preToolUse"
        case .beforeReadFile:
            "beforeReadFile"
        case .preToolUseCapitalized:
            "PreToolUse"
        case .other(let raw):
            raw
        }
    }

    public var strictMatch: Bool {
        switch self {
        case .beforeShellExecution, .preToolUse, .beforeReadFile:
            true
        case .preToolUseCapitalized, .other:
            false
        }
    }

    public var looseMatch: Bool {
        switch self {
        case .beforeShellExecution, .preToolUse, .preToolUseCapitalized:
            true
        case .beforeReadFile, .other:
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
