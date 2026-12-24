import Foundation

// MARK: - Muse

/// Muse tool-name vocabulary (codec `tool_name`; no scan adapter).
///
/// Shell is the observed lowercase `bash` (live probe 2026-10-26,
/// `planning/muse-wire-probe-fixtures.md` P1), strict and loose. Of the file
/// tools only `read_file` was seen there. The rest are the shared
/// `FileToolKind` aliases and `apply_patch`, taken as Muse's too: a wrong
/// guess checks a tool Muse does not have, a missing one leaves it unchecked.
public enum MuseToolName: Sendable, Equatable, Hashable, Codable {
    /// `bash`: strict + loose shell.
    case bash
    /// A shared file-tool alias: strict file tool (`FileToolKind`).
    case file(FileToolKind)
    /// `apply_patch`: strict file tool; one call may change many files
    /// (`FileToolAction.patched`).
    case applyPatch
    /// Unknown spelling, carried verbatim. Never matches.
    case other(String)

    public init(wireValue: String) {
        switch wireValue {
        case "bash":
            self = .bash
        case "apply_patch":
            self = .applyPatch
        default:
            self = FileToolKind(toolName: wireValue).map(Self.file) ?? .other(wireValue)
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
        case .file(let kind):
            kind.ledgerName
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
        case .file(let kind):
            .file(kind)
        case .applyPatch:
            .file(.edit)
        case .other:
            .foreign
        }
    }

    public var looseMatch: HostToolMatch {
        switch self {
        case .bash:
            .shell
        case .file, .applyPatch, .other:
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
