import Foundation

// MARK: - OpenCode

/// OpenCode tool-name vocabulary (codec `tool` + adapter `part.tool`).
///
/// Note the reversed policy direction: strict admits the TUI door
/// `session.shell`, while the loose store adapter only ever sees `bash`.
/// No event gate, no file tools.
public enum OpenCodeToolName: Sendable, Equatable, Hashable, Codable {
    /// `bash`: strict + loose shell.
    case bash
    /// `session.shell`: strict-only shell (same shell door, TUI id).
    case sessionShell
    /// Unknown spelling, carried verbatim. Never matches.
    case other(String)

    public init(wireValue: String) {
        switch wireValue {
        case "bash":
            self = .bash
        case "session.shell":
            self = .sessionShell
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
        case .sessionShell:
            "session.shell"
        case .other(let raw):
            raw
        }
    }

    public var strictMatch: HostToolMatch {
        switch self {
        case .bash, .sessionShell:
            .shell
        case .other:
            .foreign
        }
    }

    public var looseMatch: HostToolMatch {
        switch self {
        case .bash:
            .shell
        case .sessionShell, .other:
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
