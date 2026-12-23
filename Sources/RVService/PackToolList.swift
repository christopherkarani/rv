import Foundation
import RVDomain
import RVPacks
import RVPolicy

/// One line of `rv packs`: a tool, all of its packs (`PackFamilies`) and
/// what they stop.
public struct PackTool: Equatable, Sendable, Identifiable {
    public enum State: Equatable, Sendable {
        case on
        case off
        /// Some of the tool's packs are on, from before they were one tool
        /// or turned on by their own name.
        case part(on: Int, of: Int)
    }

    /// The lead pack.
    public var id: PackID
    public var packIDs: [PackID]
    public var name: String
    /// What a person types for it: `rv protect <typed>`.
    public var typed: String
    public var kind: String
    /// Reads after "stops agents".
    public var line: String
    public var state: State
    /// The tool's command is on this Mac's PATH.
    public var isHere: Bool
    public var isRequiredByTeam: Bool
    /// Commands it stops, worst first.
    public var stops: [String]
    /// Everyday commands it leaves alone.
    public var runs: [String]
    /// Other names typing finds it by.
    public var otherNames: [String]
}

/// Every tool rv has a pack for, and the search over them.
public struct PackToolList: Equatable, Sendable {
    /// A heading and the tools under it.
    public struct Section: Equatable, Sendable {
        public var title: String
        public var hits: [Hit]
    }

    public struct Hit: Equatable, Sendable {
        public var tool: PackTool
        /// The command that matched what was typed, when a name didn't.
        public var command: String?
    }

    public static let guessTitle = "Did you mean"

    public var tools: [PackTool]
    /// The owner's packs that didn't load.
    public var broken: [CustomPackProblem]

    public init(tools: [PackTool], broken: [CustomPackProblem] = []) {
        self.tools = tools
        self.broken = broken
        searchable = tools.map(Searchable.init)
    }

    /// `home`'s packs. `onPath` answers whether a command is on PATH; it is
    /// never run.
    public static func load(home: HomeDirectory, onPath: (String) -> Bool) throws -> PackToolList {
        let library = try PackLibraries.current(home: home)
        let documents = library.allDocuments(builtIn: try PackRegistry.loadAllDocuments())
        let byID = Dictionary(documents.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let snapshot = try PacksFacade.list(home: home)
        let rows = Dictionary(snapshot.packs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let names = try ProtectTools.current(home: home)
        let here = Set(PackDisplay.commands.filter { $0.commands.contains(where: onPath) }
            .compactMap { PackID(rawValue: $0.pack).map(PackFamilies.lead(of:)) })
        let tools = snapshot.packs.filter { PackFamilies.lead(of: $0.id) == $0.id }.map { row in
            let packs = PackFamilies.packs(of: row.id).filter { rows[$0] != nil }
            let on = packs.filter { rows[$0]?.enabled == true }.count
            let stops = PackStops.of(packs.compactMap { byID[$0] }).map(\.shown)
            let first = PackListText.first[row.id.rawValue] ?? []
            let allowed = byID[row.id]?.guidance.flatMap(\.examples.allow) ?? []
            return PackTool(
                id: row.id, packIDs: packs, name: PackDisplay.name(row.id, fallback: row.name),
                typed: names.target(row.id)?.tool ?? row.id.rawValue,
                kind: row.isCustom ? "Yours" : PackDisplay.kind(of: row.category) ?? "Other",
                line: PackListText.stops[row.id.rawValue]
                    ?? PackDisplay.stopsLine(row.id, description: row.description) ?? row.description,
                state: on == packs.count ? .on : on == 0 ? .off : .part(on: on, of: packs.count),
                isHere: here.contains(row.id),
                isRequiredByTeam: packs.contains { rows[$0]?.requiredByOrganization == true },
                stops: first + stops.filter { first.contains($0) == false },
                runs: PackListText.everyday[row.id.rawValue] ?? everyday(allowed),
                otherNames: (PackListText.words[row.id.rawValue] ?? "").split(separator: " ").map(String.init))
        }
        return PackToolList(
            tools: tools.sorted { ($0.name.lowercased(), $0.id.rawValue) < ($1.name.lowercased(), $1.id.rawValue) },
            broken: snapshot.refusedCustomPacks)
    }

    /// Up to three of the packs' own "this runs" examples, without the
    /// help pages and contrived ones.
    private static func everyday(_ examples: [String]) -> [String] {
        var out: [String] = []
        for example in examples.map(PackStops.shown)
        where example.contains("--help") == false && example.contains("$(") == false
            && example.hasPrefix("curl ") == false && example.hasPrefix("http ") == false
            && out.contains(example) == false {
            out.append(example)
            if out.count == 3 { break }
        }
        return out
    }

    public var onCount: Int { tools.filter { $0.state == .on }.count }

    // MARK: Search

    /// Everything, in the order someone needs it: tools on this Mac that
    /// aren't fully on, what's on, then the rest by kind.
    public func sections() -> [Section] {
        let start = dayOnePackIDs
        let missing = tools.filter { $0.isHere && $0.state != .on || $0.isPart }
        let on = tools.filter { $0.state == .on }.sorted { lhs, rhs in
            (start.firstIndex(of: lhs.id) ?? .max, lhs.name.lowercased())
                < (start.firstIndex(of: rhs.id) ?? .max, rhs.name.lowercased())
        }
        let rest = tools.filter { $0.isHere == false && $0.state == .off }
        let known = PackDisplay.kinds.map(\.name)
        let kinds = ["Yours"] + known + Set(rest.map(\.kind)).subtracting(known + ["Yours"]).sorted()
        return ([("On this Mac, off", missing), ("On", on)] + kinds.map { kind in (kind, rest.filter { $0.kind == kind }) })
            .filter { $0.1.isEmpty == false }
            .map { Section(title: $0.0, hits: $0.1.map { Hit(tool: $0, command: nil) }) }
    }

    /// The tools `typed` finds, best first: by name or nickname, then by
    /// kind, then by a command their packs stop; a close misspelling only
    /// when nothing else matches. Words match from their start, so `tf`
    /// never finds GitHub for being a "platform".
    public func search(_ typed: String) -> [Section] {
        let query = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard query.isEmpty == false else { return sections() }
        let words = Self.words(query)
        var found: [(rank: Rank, hit: Hit)] = zip(tools, searchable).compactMap { tool, entry in
            entry.match(query, words: words).map { ($0.rank, Hit(tool: tool, command: $0.command)) }
        }
        // A name or a kind is what was meant: commands that only mention
        // the word are noise beside it.
        if found.contains(where: { $0.rank.rawValue <= Rank.kind.rawValue }) { found.removeAll { $0.rank.rawValue > Rank.kind.rawValue } }
        if found.isEmpty {
            let near = zip(tools, searchable).filter { $1.isNear(query) }.map { Hit(tool: $0.0, command: nil) }
            return near.isEmpty ? [] : [Section(title: Self.guessTitle, hits: near)]
        }
        let order = found.enumerated().sorted { lhs, rhs in
            let left = lhs.element, right = rhs.element
            return (left.rank.rawValue, left.hit.tool.weight, lhs.offset)
                < (right.rank.rawValue, right.hit.tool.weight, rhs.offset)
        }
        return [Section(title: "", hits: order.map(\.element.hit))]
    }

    /// The one tool `typed` names exactly, if it does.
    public func named(_ typed: String) -> PackTool? {
        let query = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return zip(tools, searchable).first { $1.names.contains(query) || $0.packIDs.contains { $0.rawValue == query } }?.0
    }

    /// How well a tool matched, best first.
    enum Rank: Int {
        case name, nameStart, nameWord, kind, command, someWords
    }

    /// A tool's words, split once: the picker searches on every key.
    struct Searchable: Equatable, Sendable {
        var names: [String]
        var nameWords: [String]
        var kindWords: [String]
        var commands: [(shown: String, words: Set<String>)]

        static func == (lhs: Searchable, rhs: Searchable) -> Bool {
            lhs.names == rhs.names && lhs.commands.map(\.shown) == rhs.commands.map(\.shown)
        }

        init(_ tool: PackTool) {
            names = [tool.name.lowercased(), tool.typed.lowercased()] + tool.otherNames
            nameWords = PackToolList.words(tool.name)
            kindWords = PackToolList.words(tool.kind)
            commands = tool.stops.map { ($0, Set(PackToolList.words($0))) }
        }

        func match(_ query: String, words: [String]) -> (rank: Rank, command: String?)? {
            if names.contains(query) { return (.name, nil) }
            if names.contains(where: { $0.hasPrefix(query) }) { return (.nameStart, nil) }
            if nameWords.contains(where: { $0.hasPrefix(query) }) { return (.nameWord, nil) }
            guard query.count > 2, words.isEmpty == false else { return nil }
            if words.count == 1, kindWords.contains(where: { $0.hasPrefix(query) }) { return (.kind, nil) }
            // Arguments (`shop-1`, `s3://…`) are the person's own: words with
            // a digit don't have to match.
            let needed = words.filter { word in word.contains(where: \.isNumber) == false }
            if needed.isEmpty == false, let hit = commands.first(where: { entry in
                needed.allSatisfy { word in entry.words.contains { $0.hasPrefix(word) } }
            }) { return (.command, hit.shown) }
            // A pasted command with arguments of its own: the tool it starts
            // with, and the stop it shares most words with (two at least).
            guard words.count > 1, let first = words.first, names.contains(first) else { return nil }
            var best: (count: Int, shown: String)?
            for entry in commands {
                let count = words.filter(entry.words.contains).count
                if count > max(1, best?.count ?? 1) { best = (count, entry.shown) }
            }
            return (.someWords, best?.shown)
        }

        func isNear(_ query: String) -> Bool {
            guard query.count > 3 else { return false }
            let limit = query.count > 5 ? 2 : 1
            return names.contains { $0.count > 3 && PacksConfigStore.nearestSelection(to: query, in: [$0]) != nil
                && abs($0.count - query.count) <= limit }
        }
    }

    private let searchable: [Searchable]

    static func words(_ text: String) -> [String] {
        text.lowercased().split { $0.isLetter == false && $0.isNumber == false }.map(String.init)
    }
}

extension PackTool {
    public var isPart: Bool { if case .part = state { true } else { false } }

    /// Within one rank: what's on, then what's on this Mac, then the rest.
    fileprivate var weight: Int { state == .on ? 0 : isPart ? 1 : isHere ? 2 : 3 }
}
