import Foundation

// MARK: - Antigravity

/// Antigravity tool-name vocabulary (codec `toolCall.name`; no scan adapter).
///
/// Native file-tool names map onto the closed `FileToolKind` ledger kinds,
/// replacing the codec's private mapping. Both policies agree — there is
/// no loose-side store to diverge. No event field on this wire.
public enum AntigravityToolName: Sendable, Equatable, Hashable, Codable {
    /// `run_command`: strict + loose shell.
    case runCommand
    /// `view_file`: file tool, reads as `FileToolKind.read`.
    case viewFile
    /// `replace_file_content`: file tool, reads as `FileToolKind.edit`.
    case replaceFileContent
    /// `multi_replace_file_content`: file tool, reads as `FileToolKind.edit`.
    case multiReplaceFileContent
    /// `write_to_file`: file tool, reads as `FileToolKind.write`.
    case writeToFile
    /// Unknown spelling, carried verbatim. Never matches.
    case other(String)

    public init(wireValue: String) {
        switch wireValue {
        case "run_command":
            self = .runCommand
        case "view_file":
            self = .viewFile
        case "replace_file_content":
            self = .replaceFileContent
        case "multi_replace_file_content":
            self = .multiReplaceFileContent
        case "write_to_file":
            self = .writeToFile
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
        case .runCommand:
            "run_command"
        case .viewFile:
            "view_file"
        case .replaceFileContent:
            "replace_file_content"
        case .multiReplaceFileContent:
            "multi_replace_file_content"
        case .writeToFile:
            "write_to_file"
        case .other(let raw):
            raw
        }
    }

    /// The closed file kind for file-tool cases, nil otherwise.
    public var fileKind: FileToolKind? {
        switch self {
        case .viewFile:
            .read
        case .replaceFileContent, .multiReplaceFileContent:
            .edit
        case .writeToFile:
            .write
        case .runCommand, .other:
            nil
        }
    }

    public var strictMatch: HostToolMatch {
        switch self {
        case .runCommand:
            .shell
        case .viewFile:
            .file(.read)
        case .replaceFileContent, .multiReplaceFileContent:
            .file(.edit)
        case .writeToFile:
            .file(.write)
        case .other:
            .foreign
        }
    }

    public var looseMatch: HostToolMatch {
        switch self {
        case .runCommand:
            .shell
        case .viewFile:
            .file(.read)
        case .replaceFileContent, .multiReplaceFileContent:
            .file(.edit)
        case .writeToFile:
            .file(.write)
        case .other:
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
