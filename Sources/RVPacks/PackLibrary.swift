import Foundation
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
        let clashes = CustomPack.clash(builtIn: builtInIndex) != nil
        let standIns = clashes ? [] : custom.refused.compactMap(Self.failClosed)
        self.failClosedDocuments = standIns
        let ids = (clashes ? [] : custom.loaded.map(\.id)) + standIns.map(\.id)
        if ids.isEmpty == false {
            index.categories[CustomPack.namespace] = ids.sorted { $0.rawValue < $1.rawValue }
            index.packCount += ids.count
        }
        self.index = index
    }

    /// The custom packs that loaded (empty when the bundled index clashes).
    public var customDocuments: [PackDocument] {
        index.categories[CustomPack.namespace] == nil ? [] : custom.loaded
    }

    /// One stand-in per refused pack whose keywords rv could still read: a
    /// single high rule that stops any command with one of those keywords,
    /// with the refusal as its reason. Only a pack the owner turned on is
    /// walked, so an enabled pack that breaks (say its file becomes
    /// writable by others) keeps stopping its tool's commands instead of
    /// silently stopping nothing. Never listed as a loaded pack.
    public let failClosedDocuments: [PackDocument]

    /// What an evaluate session compiles: loaded packs and stand-ins.
    public var customSnapshots: [PackSnapshot] { (customDocuments + failClosedDocuments).map(\.snapshot) }

    /// Every custom id `[packs]` may name without it being a mistake: the
    /// loaded ones and every refused one (its refusal is reported as such).
    public var customSelections: [String] {
        Array(Set(custom.loaded.map(\.id.rawValue) + custom.refused.compactMap { $0.packID?.rawValue })).sorted()
    }

    /// The rule a stand-in carries (`custom.acme:not-loaded`).
    public static let failClosedRuleName = "not-loaded"

    /// A stand-in stops every command holding one of the pack's keywords,
    /// so a very broad keyword (`.`, `-`) stops nearly everything while the
    /// pack is refused. That costs availability only, never safety; the
    /// owner fixes the file or turns the pack off.
    static func failClosed(_ problem: CustomPackProblem) -> PackDocument? {
        guard let id = problem.packID, CustomPack.stem(of: id) != nil, problem.keywords.isEmpty == false else {
            return nil
        }
        let words = problem.keywords.map { keyword -> String in
            let escaped = NSRegularExpression.escapedPattern(for: keyword)
            return keyword.unicodeScalars.allSatisfy({ (97...122).contains($0.value) })
                ? "\\b\(escaped)\\b" : escaped
        }
        let reason = "\(id.rawValue) is on but did not load (\(problem.why)), so rv stops its commands until it is fixed"
        return PackDocument(
            id: id,
            name: id.rawValue,
            description: "did not load: \(problem.why)",
            category: CustomPack.namespace,
            keywords: problem.keywords,
            safe: [],
            destructive: [DestructiveRule(
                name: failClosedRuleName, pattern: "(?i)(?:\(words.joined(separator: "|")))", severity: .high,
                reason: reason, explanation: nil)],
            enabledByDefault: false,
            guidance: [RuleGuidance(
                ruleID: RuleID(pack: id, pattern: failClosedRuleName),
                whoActs: "you: fix \(problem.fileName) in ~/.config/rv/packs (rv packs test \(id.rawValue))")]
        )
    }

    /// Whether `id` is one of the owner's packs (loaded or refused).
    public func isCustom(_ id: PackID) -> Bool {
        CustomPack.stem(of: id) != nil
    }

    /// `documents` (the bundled catalog) with the loaded custom packs, by id.
    public func allDocuments(builtIn documents: [PackDocument]) -> [PackDocument] {
        (documents + customDocuments).sorted { $0.id.rawValue < $1.id.rawValue }
    }
}
