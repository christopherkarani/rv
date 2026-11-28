import RVDomain

public struct PackRow: Equatable, Sendable {
    public var id: PackID
    public var isEnabled: Bool
    public var summary: String

    public init(id: PackID, isEnabled: Bool, summary: String) {
        self.id = id
        self.isEnabled = isEnabled
        self.summary = summary
    }
}

public struct PacksViewModel: Equatable, Sendable {
    public var rows: [PackRow]

    public init(rows: [PackRow]) {
        self.rows = rows
    }

    /// Creates a packs list from the enabled set and catalog summaries.
    public static func make(
        enabled: [PackID],
        catalog: [(id: PackID, summary: String)]
    ) -> PacksViewModel {
        let on = Set(enabled)
        let rows = catalog.map { item in
            PackRow(id: item.id, isEnabled: on.contains(item.id), summary: item.summary)
        }
        return PacksViewModel(rows: rows)
    }
}

package func packsViewModel(enabled: [PackID], catalog: [(PackID, String)]) -> PacksViewModel {
    PacksViewModel.make(enabled: enabled, catalog: catalog.map { (id: $0.0, summary: $0.1) })
}

// MARK: - Grouped pack presentation

/// A pack row used by the grouped catalog presentation.
public struct GroupedPackRow: Equatable, Sendable {
    /// The stable pack identifier.
    public var id: PackID
    /// The human-readable pack name.
    public var name: String
    /// The catalog category containing the pack.
    public var category: String
    /// The short description shown in verbose output.
    public var description: String
    /// Whether the pack is in the effective enabled set.
    public var isEnabled: Bool
    /// The number of safe patterns in the pack.
    public var safePatternCount: Int
    /// The number of destructive rules in the pack.
    public var destructivePatternCount: Int
    /// The safe patterns shown by verbose expansion.
    public var safePatterns: [NamedPattern]
    /// The destructive rules shown by verbose expansion.
    public var destructivePatterns: [DestructiveRule]
    /// One of the owner's packs (G5), shown as yours.
    public var isCustom: Bool = false

    /// Creates a grouped pack row.
    public init(
        id: PackID,
        name: String,
        category: String,
        description: String,
        isEnabled: Bool,
        safePatternCount: Int,
        destructivePatternCount: Int,
        safePatterns: [NamedPattern] = [],
        destructivePatterns: [DestructiveRule] = [],
        isCustom: Bool = false
    ) {
        self.id = id
        self.name = name
        self.category = category
        self.description = description
        self.isEnabled = isEnabled
        self.safePatternCount = safePatternCount
        self.destructivePatternCount = destructivePatternCount
        self.safePatterns = safePatterns
        self.destructivePatterns = destructivePatterns
        self.isCustom = isCustom
    }
}

/// One of the owner's packs that rv refused to load, with the reason.
public struct RefusedPackRow: Equatable, Sendable {
    /// The pack id (`custom.acme_deploy`), or the file name when it makes none.
    public var label: String
    /// The category it would join (`custom`).
    public var category: String
    /// One line: `rule drop-tenant: pattern does not compile (...)`.
    public var why: String

    public init(label: String, category: String, why: String) {
        self.label = label
        self.category = category
        self.why = why
    }
}

/// Packs grouped by their catalog category.
public struct PackCategoryGroup: Equatable, Sendable {
    /// The category identifier.
    public var category: String
    /// The packs in this category, sorted by stable identifier.
    public var packs: [GroupedPackRow]
    /// The owner's packs in this category that did not load.
    public var refused: [RefusedPackRow]

    /// Creates a category group.
    public init(category: String, packs: [GroupedPackRow], refused: [RefusedPackRow] = []) {
        self.category = category
        self.packs = packs
        self.refused = refused
    }

    /// The owner's own packs (G5): shown as `custom (yours)`.
    public var isYours: Bool { packs.contains(where: \.isCustom) || refused.isEmpty == false }

    /// The number of enabled packs in the group.
    public var enabledCount: Int { packs.filter(\.isEnabled).count }
    /// The number of packs in the group.
    public var totalCount: Int { packs.count }
}

/// The complete grouped pack catalog used by the TUI renderer.
public struct PacksGroupedViewModel: Equatable, Sendable {
    /// The sorted category groups.
    public var groups: [PackCategoryGroup]
    /// The catalog-wide enabled count.
    public var enabledCount: Int
    /// The catalog-wide pack count.
    public var totalCount: Int

    /// Creates a grouped pack view model.
    public init(groups: [PackCategoryGroup], enabledCount: Int, totalCount: Int) {
        self.groups = groups
        self.enabledCount = enabledCount
        self.totalCount = totalCount
    }
}

/// Groups pack rows by category and sorts both categories and pack IDs.
///
/// - Parameters:
///   - rows: The rows to group.
///   - enabledCount: The catalog-wide enabled count.
///   - totalCount: The catalog-wide pack count.
/// - Returns: A deterministic grouped view model.
public func groupedPacksViewModel(
    rows: [GroupedPackRow],
    enabledCount: Int,
    totalCount: Int,
    refused: [RefusedPackRow] = []
) -> PacksGroupedViewModel {
    var byCategory: [String: [GroupedPackRow]] = [:]
    for row in rows {
        byCategory[row.category, default: []].append(row)
    }
    var refusedByCategory: [String: [RefusedPackRow]] = [:]
    for row in refused {
        refusedByCategory[row.category, default: []].append(row)
        if byCategory[row.category] == nil { byCategory[row.category] = [] }
    }
    let groups = byCategory
        .map { (cat, packs) in
            PackCategoryGroup(
                category: cat, packs: packs.sorted { $0.id.rawValue < $1.id.rawValue },
                refused: (refusedByCategory[cat] ?? []).sorted { $0.label < $1.label })
        }
        .sorted { $0.category < $1.category }
    return PacksGroupedViewModel(groups: groups, enabledCount: enabledCount, totalCount: totalCount)
}
