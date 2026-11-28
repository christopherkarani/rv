import RVDomain

/// The bundled index with the owner's custom packs beside it: what pack
/// selection (`[packs]`, `rv protect`, `rv packs`) reads.
///
/// Custom packs that load join one more category, `custom`, so every rule
/// that expands and orders selections (`PackSet`) treats them like any
/// other pack. With no custom pack loaded, `index` is the bundled index
/// exactly, so a bundled-only setup resolves byte for byte as before.
public struct PackLibrary: Equatable, Sendable {
    public let builtInIndex: PackIndex
    /// Bundled index plus the `custom` category when any custom pack loaded.
    public let index: PackIndex
    public let custom: CustomPackSet

    public init(builtInIndex: PackIndex, custom: CustomPackSet) {
        self.builtInIndex = builtInIndex
        self.custom = custom
        var index = builtInIndex
        if custom.loaded.isEmpty == false, CustomPack.clash(builtIn: builtInIndex) == nil {
            index.categories[CustomPack.namespace] = custom.loaded.map(\.id)
            index.packCount += custom.loaded.count
        }
        self.index = index
    }

    /// The custom packs that loaded (empty when the bundled index clashes).
    public var customDocuments: [PackDocument] {
        index.categories[CustomPack.namespace] == nil ? [] : custom.loaded
    }

    public var customSnapshots: [PackSnapshot] { customDocuments.map(\.snapshot) }

    /// Whether `id` is one of the owner's packs (loaded or refused).
    public func isCustom(_ id: PackID) -> Bool {
        CustomPack.stem(of: id) != nil
    }

    /// `documents` (the bundled catalog) with the loaded custom packs, by id.
    public func allDocuments(builtIn documents: [PackDocument]) -> [PackDocument] {
        (documents + customDocuments).sorted { $0.id.rawValue < $1.id.rawValue }
    }
}
