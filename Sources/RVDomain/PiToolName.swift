import Foundation

/// Pi tool-name vocabulary (codec `toolName` + adapter `toolCall` name).
///
/// Strict admits bash plus Pi's file tools (read, write, edit, grep, find, ls);
/// loose (the session-store scan) still extracts shell commands only.
public enum PiToolName: Sendable, Equatable, Hashable, Codable {
    /// `bash`: strict + loose shell.
    case bash
    /// `read`: strict file tool, reads as `FileToolKind.read`.
    case read
    /// `write`: strict file tool, reads as `FileToolKind.write`.
    case write
    /// `edit`: strict file tool, reads as `FileToolKind.edit`.
    case edit
    /// `grep`: strict search tool; its path (or a secret-naming glob)
    /// reads as `FileToolKind.read`, like Claude's `Grep`.
    case grep
    /// `find`: strict search tool; its path or glob pattern reads as
    /// `FileToolKind.read`, like Claude's `Glob`.
    case find
    /// `ls`: strict listing tool; its path reads as `FileToolKind.read`.
    case ls
    /// Unknown spelling, carried verbatim. Never matches.
    case other(String)

    public init(wireValue: String) {
        switch wireValue {
        case "bash":
            self = .bash
        case "read":
            self = .read
        case "write":
            self = .write
        case "edit":
            self = .edit
        case "grep":
            self = .grep
        case "find":
            self = .find
        case "ls":
            self = .ls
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
            "bash"
        case .read:
            "read"
        case .write:
            "write"
        case .edit:
            "edit"
        case .grep:
            "grep"
        case .find:
            "find"
        case .ls:
            "ls"
        case .other(let raw):
            raw
        }
    }

    /// The closed file kind rv judges this tool's path as, nil for
    /// non-file tools.
    public var fileKind: FileToolKind? {
        switch self {
        case .read, .grep, .find, .ls:
            .read
        case .write:
            .write
        case .edit:
            .edit
        case .bash, .other:
            nil
        }
    }

    /// Strict-policy table (hook codec): bash is shell, the file and
    /// search tools are file tools of their `fileKind`.
    public var strictMatch: HostToolMatch {
        switch self {
        case .bash:
            .shell
        case .read, .write, .edit, .grep, .find, .ls:
            fileKind.map(HostToolMatch.file) ?? .foreign
        case .other:
            .foreign
        }
    }

    /// Loose-policy table (scan adapter). The adapter extracts shell
    /// commands only, so file spellings are foreign here.
    public var looseMatch: HostToolMatch {
        switch self {
        case .bash:
            .shell
        case .read, .write, .edit, .grep, .find, .ls, .other:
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
