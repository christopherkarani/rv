public struct PackID: RawRepresentable, Hashable, Sendable, Equatable, Codable {
    public let rawValue: String

    /// A spelling from the wire, a file or a person: nil unless valid.
    public init?(rawValue: String) {
        guard Self.isValid(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    /// The id prefix of a pack the owner wrote (`custom.acme_deploy`).
    public static let ownerNamespace = "custom"

    /// A pack the owner wrote (`~/.config/rv/packs`), not one rv ships.
    public var isOwnerWritten: Bool { rawValue.hasPrefix(Self.ownerNamespace + ".") }

    public init?(validating rawValue: String) {
        self.init(rawValue: rawValue)
    }

    /// The one unvalidated way in, for spellings rv itself writes down
    /// (the constants below, tests). Not for text that came from outside.
    package init(unchecked rawValue: String) {
        self.rawValue = rawValue
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let validated = PackID(validating: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "invalid PackID"
            )
        }
        self = validated
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// A spelling written in rv's own source, so not optional: only a
    /// literal fits `StaticString`, never text that came from outside.
    /// Same as `init(unchecked:)`. A literal whose type nothing else fixes
    /// is still a `String` and gets the validating init.
    package init(rawValue literal: StaticString) {
        self.init(unchecked: "\(literal)")
    }

    public static let coreFilesystem = PackID(unchecked: "core.filesystem")
    public static let coreGit = PackID(unchecked: "core.git")
    public static let coreSecrets = PackID(unchecked: "core.secrets")
    /// Laya judge denies (`laya-block` pins, `laya-review` asks). Not a
    /// loadable pack; the ID exists so pin derivation survives IPC, where
    /// `boundReview` is intentionally stripped.
    public static let coreJudge = PackID(unchecked: "core.judge")
    /// Host MCP config writes while rv's MCP gateway is in use
    /// (`MCPHostConfigPaths`). Not a loadable pack: an owner may approve
    /// one through allow-once, so it must not pin like `core.secrets`.
    public static let coreMCP = PackID(unchecked: "core.mcp")
    public static let systemDisk = PackID(unchecked: "system.disk")

    public static func isValid(_ rawValue: String) -> Bool {
        let scalars = Array(rawValue.unicodeScalars)
        guard let first = scalars.first, first.isASCII, first.isLowercaseASCIILetter else {
            return false
        }
        var index = 1
        var sawDot = false
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "." {
                if sawDot { return false }
                sawDot = true
                let next = index + 1
                guard next < scalars.count else { return false }
                let child = scalars[next]
                guard child.isASCII, child.isLowercaseASCIILetter else { return false }
                index += 2
                continue
            }
            guard scalar.isASCII, scalar.isPackIDBody else { return false }
            index += 1
        }
        return true
    }
}

extension Unicode.Scalar {
    fileprivate var isLowercaseASCIILetter: Bool {
        (97...122).contains(value)
    }

    fileprivate var isPackIDBody: Bool {
        isLowercaseASCIILetter || (48...57).contains(value) || self == "_"
    }
}

/// The pack name (`core.git`). Diagnostic text; see `RuleID`.
extension PackID: CustomStringConvertible, CustomReflectable {
    public var description: String { rawValue }

    public var customMirror: Mirror { Mirror(self, children: [:]) }
}
