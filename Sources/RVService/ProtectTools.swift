import Foundation
import RVDomain
import RVPacks
import RVPolicy

/// A pack `rv protect <tool>` names, with the words it shows.
public struct ProtectTarget: Equatable, Sendable {
    public var packID: PackID
    /// Every pack it turns on: all of a tool's packs when its lead pack was
    /// named by tool name (`aws`), else the one pack (`PackFamilies`).
    public var packIDs: [PackID]
    /// The pack's display name (`Redis`, `Terraform`, `kubectl`).
    public var name: String
    /// The name a person types for it (`redis`), for the next command.
    public var tool: String

    public init(packID: PackID, packIDs: [PackID]? = nil, name: String, tool: String) {
        self.packID = packID
        self.packIDs = packIDs ?? [packID]
        self.name = name
        self.tool = tool
    }
}

/// What a typed tool name resolves to.
public enum ProtectResolution: Equatable, Sendable {
    case found(ProtectTarget)
    /// Not a name rv knows; `target` is the nearest one (`reddis` → Redis).
    case nearest(ProtectTarget)
    case unknown
}

/// Plain tool names to bundled packs (`PackToolNames`), and the nearest
/// name for a typo. A pack id (`database.redis`) also names its pack.
public struct ProtectTools: Sendable {
    private let documents: [PackID: PackDocument]
    private let table: [String: PackID]
    /// The name each pack is shown with in the next command: its shortest
    /// tool name.
    private let toolName: [PackID: String]

    /// `custom` are the owner's packs (G5). They answer to their file name
    /// (`acme_deploy`), and to a one-word display name, only where no
    /// bundled pack or alias already has that name: a custom pack never
    /// takes a name from a bundled one.
    public init(documents: [PackDocument], custom: [PackDocument] = []) {
        self.documents = Dictionary((documents + custom).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var table = PackToolNames.table(documents: documents)
        for document in custom.sorted(by: { $0.id.rawValue < $1.id.rawValue }) {
            guard let stem = CustomPack.stem(of: document.id) else { continue }
            let display = document.name.lowercased()
            var names = [stem]
            if display.contains(" ") == false, display.contains("/") == false, display.isEmpty == false {
                names.append(display)
            }
            for name in names where table[name] == nil && PackToolNames.aliases[name] == nil {
                table[name] = document.id
            }
        }
        self.table = table
        var names: [PackID: String] = [:]
        for (name, id) in table.sorted(by: { ($0.key.count, $0.key) < ($1.key.count, $1.key) }) where names[id] == nil {
            if name.contains(" ") == false { names[id] = name }
        }
        toolName = names
    }

    public static func bundled() throws -> ProtectTools {
        try ProtectTools(documents: PackRegistry.loadAllDocuments())
    }

    /// The bundled packs and `home`'s custom packs.
    public static func current(home: HomeDirectory?) throws -> ProtectTools {
        let library = try PackLibraries.current(home: home)
        return try ProtectTools(
            documents: PackRegistry.loadAllDocuments(), custom: library.customDocuments + library.failClosedDocuments)
    }

    /// The next command names the tool the way it was typed (or the
    /// nearest name), so `rv protect terraform` offers `rv protect
    /// terraform off`, not another name for the same pack.
    public func resolve(_ typed: String) -> ProtectResolution {
        let word = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let id = table[word], var target = target(id) {
            target.tool = word
            return .found(target)
        }
        if let typed = PackID(rawValue: word), let id = documents[typed]?.id, var target = target(id) {
            // A pack id is that pack alone, not the whole tool.
            target.packIDs = [id]
            return .found(target)
        }
        guard word.isEmpty == false,
              let near = PacksConfigStore.nearestSelection(to: word, in: Array(table.keys).sorted()),
              let id = table[near], var target = target(id)
        else { return .unknown }
        target.tool = near
        return .nearest(target)
    }

    /// For a name rv does not know: the pack whose keywords or
    /// description mention it (`atlas` → a pack that says Atlas), else nil.
    public func closest(_ typed: String) -> ProtectTarget? {
        let word = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard word.count >= 3 else { return nil }
        let hit = documents.values.sorted { $0.id.rawValue < $1.id.rawValue }.first { document in
            document.keywords.contains { $0.lowercased() == word }
                || document.description.lowercased().contains(word)
        }
        return hit.flatMap { target($0.id) }
    }

    /// The name people say (`terraform`, `aws`) when it is one word that
    /// names the pack, over the shortest one (`tf`).
    private func said(_ id: PackID) -> String? {
        guard let document = documents[id] else { return nil }
        let words = [PackDisplay.name(id, fallback: document.name).lowercased()]
            + (PackListText.words[id.rawValue] ?? "").split(separator: " ").map(String.init)
            + (id.rawValue.split(separator: ".").last.map { [String($0)] } ?? [])
        return words.first { $0.contains(" ") == false && table[$0] == id }
    }

    public func target(_ id: PackID) -> ProtectTarget? {
        guard let document = documents[id] else { return nil }
        return ProtectTarget(
            packID: id,
            packIDs: PackFamilies.packs(of: id).filter { documents[$0] != nil },
            name: document.name,
            tool: said(id) ?? toolName[id] ?? id.rawValue
        )
    }
}
