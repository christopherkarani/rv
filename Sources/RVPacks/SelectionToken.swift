import RVDomain

/// One classified operator selection: a pack ID, a category name, or a preset name.
public enum SelectionToken: Hashable, Sendable {
    case id(PackID)
    case category(String)
    case preset(String)
    /// Not a pack id, category or preset, and not even a valid pack id
    /// spelling. Kept as typed so a rejection can name it.
    case unknown(String)

    public var rawValue: String {
        switch self {
        case .id(let id):
            return id.rawValue
        case .category(let name):
            return name
        case .preset(let name):
            return name
        case .unknown(let raw):
            return raw
        }
    }

    /// Classifies one operator string into tokens. One string may match several
    /// families at once (a preset sharing a category's name); every match is
    /// returned so expansion stays additive. Unknown strings surface as `.id` so
    /// rejection carries the operator's own spelling.
    public static func tokens(from raw: String, index: PackIndex) -> [SelectionToken] {
        var tokens: [SelectionToken] = []
        if index.categories[raw] != nil {
            tokens.append(.category(raw))
        }
        if index.presets[raw] != nil {
            tokens.append(.preset(raw))
        }
        guard let id = PackID(rawValue: raw) else {
            return tokens.isEmpty ? [.unknown(raw)] : tokens
        }
        if tokens.isEmpty || index.packIDs.contains(id) {
            tokens.append(.id(id))
        }
        return tokens
    }
}
