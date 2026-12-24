import Foundation

// MARK: - OpenClaw

/// OpenClaw tool-name vocabulary (codec `toolName` + adapter `name`).
///
/// `exec` is the only shell, strict and loose. The file tools are strict
/// only: a scan reads shell commands. No event gate.
/// The `code_mode_exec` exclusion reads `OpenClawToolKind`, below.
public enum OpenClawToolName: Sendable, Equatable, Hashable, Codable {
    /// `exec`: strict + loose shell.
    case exec
    /// `read`: strict file tool.
    case read
    /// `write`: strict file tool.
    case write
    /// `edit`: strict file tool.
    case edit
    /// `apply_patch`: strict file tool; one call may change many files
    /// (`FileToolAction.patched`).
    case applyPatch
    /// Unknown spelling, carried verbatim. Never matches.
    case other(String)

    public init(wireValue: String) {
        switch wireValue {
        case "exec":
            self = .exec
        case "read":
            self = .read
        case "write":
            self = .write
        case "edit":
            self = .edit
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
        case .exec:
            "exec"
        case .read:
            "read"
        case .write:
            "write"
        case .edit:
            "edit"
        case .applyPatch:
            "apply_patch"
        case .other(let raw):
            raw
        }
    }

    public var strictMatch: HostToolMatch {
        switch self {
        case .exec:
            .shell
        case .read:
            .file(.read)
        case .write:
            .file(.write)
        case .edit, .applyPatch:
            .file(.edit)
        case .other:
            .foreign
        }
    }

    public var looseMatch: HostToolMatch {
        switch self {
        case .exec:
            .shell
        case .read, .write, .edit, .applyPatch, .other:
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

/// OpenClaw `toolKind` discriminator vocabulary (codec-only concept).
///
/// `code_mode_exec` is a strict-side exclusion: the codec returns foreign
/// before tool matching. No policies — adapters never read this field.
public enum OpenClawToolKind: Sendable, Equatable, Hashable, Codable {
    /// `code_mode_exec`: excluded from shell decoding (foreign).
    case codeModeExec
    /// Any other kind, carried verbatim.
    case other(String)

    public init(wireValue: String) {
        switch wireValue {
        case "code_mode_exec":
            self = .codeModeExec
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
        case .codeModeExec:
            "code_mode_exec"
        case .other(let raw):
            raw
        }
    }

    /// True only for the excluded `code_mode_exec` kind.
    public var isExcludedCodeMode: Bool {
        switch self {
        case .codeModeExec:
            true
        case .other:
            false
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
