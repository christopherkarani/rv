public struct RuleID: Hashable, Sendable, Equatable {
    public var pack: PackID
    public var pattern: String

    public init(pack: PackID, pattern: String) {
        self.pack = pack
        self.pattern = pattern
    }

    public var rawValue: String {
        "\(pack.rawValue):\(pattern)"
    }

    /// Slash display (`core.git/reset-hard`). `rawValue` is colon (`core.git:reset-hard`).
    public var slashDisplay: String {
        "\(pack.rawValue)/\(pattern)"
    }

    public init?(rawValue: String) {
        let parts = rawValue.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
            return nil
        }
        guard let pack = PackID(validating: String(parts[0])) else {
            return nil
        }
        self.pack = pack
        pattern = String(parts[1])
    }
}

/// `pack:pattern`, the same text as `rawValue`. Diagnostic text for logs and
/// test failures; text a person reads still goes through RVPresentation.
/// Not `LosslessStringConvertible`: `init(pack:pattern:)` accepts an empty
/// pattern, which has no text form. For ids with a valid pack and a nonempty
/// pattern, `RuleID(rawValue: id.rawValue) == id` (`RuleIDDiagnosticsTests`).
extension RuleID: CustomStringConvertible, CustomReflectable {
    public var description: String { rawValue }

    /// A leaf in test output: the id reads as `core.git:reset-hard`, not as
    /// three nested lines of `PackID(rawValue:)`.
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}
