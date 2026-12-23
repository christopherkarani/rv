import Foundation

// MARK: - Hermes

/// Hermes tool-name vocabulary (codec `toolName` + adapter `name`).
///
/// `terminal` is the shell, strict and loose. `execute_code` and the file
/// tools are strict only: a scan reads shell commands. No event gate.
public enum HermesToolName: Sendable, Equatable, Hashable, Codable {
    /// `terminal`: strict + loose shell.
    case terminal
    /// `execute_code`: strict shell. Hermes runs the text as a Python script,
    /// outside its terminal, so it is read like `python3 -c`.
    case executeCode
    /// `read_file`: strict file tool.
    case readFile
    /// `write_file`: strict file tool.
    case writeFile
    /// `patch`: strict file tool. It edits one file by `path`, or every file
    /// its patch text names (`FileToolAction.patched`).
    case patch
    /// `search_files`: strict file tool, reads like Claude's `Grep` / `Glob`.
    case searchFiles
    /// Unknown spelling, carried verbatim. Never matches.
    case other(String)

    public init(wireValue: String) {
        switch wireValue {
        case "terminal":
            self = .terminal
        case "execute_code":
            self = .executeCode
        case "read_file":
            self = .readFile
        case "write_file":
            self = .writeFile
        case "patch":
            self = .patch
        case "search_files":
            self = .searchFiles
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
        case .terminal:
            "terminal"
        case .executeCode:
            "execute_code"
        case .readFile:
            "read_file"
        case .writeFile:
            "write_file"
        case .patch:
            "patch"
        case .searchFiles:
            "search_files"
        case .other(let raw):
            raw
        }
    }

    public var strictMatch: HostToolMatch {
        switch self {
        case .terminal, .executeCode:
            .shell
        case .readFile, .searchFiles:
            .file(.read)
        case .writeFile:
            .file(.write)
        case .patch:
            .file(.edit)
        case .other:
            .foreign
        }
    }

    public var looseMatch: HostToolMatch {
        switch self {
        case .terminal:
            .shell
        case .executeCode, .readFile, .writeFile, .patch, .searchFiles, .other:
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
