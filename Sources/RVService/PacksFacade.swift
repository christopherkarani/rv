import Foundation
import RVDomain
import RVHistory
import RVPacks
import RVPolicy

public struct PacksListRow: Equatable, Sendable {
    public var id: PackID
    public var name: String
    public var category: String
    public var description: String
    public var enabled: Bool
    /// Enforced by the signed organization policy (`gate.requirePacks`)
    /// whatever the user's config says; `enabled` is then true.
    public var requiredByOrganization: Bool = false
    public var safePatternCount: Int
    public var destructivePatternCount: Int
    /// The bundled safe patterns, available to verbose pack presentation.
    public var safePatterns: [NamedPattern]
    /// The bundled destructive rules, available to verbose pack presentation.
    public var destructivePatterns: [DestructiveRule]
    /// One of the owner's packs (`~/.config/rv/packs`), not a bundled one.
    public var isCustom: Bool = false
}

public struct PacksListSnapshot: Equatable, Sendable {
    public var packs: [PacksListRow]
    public var enabledCount: Int
    public var totalCount: Int
    /// The owner's packs rv refused, each with its one-line reason.
    public var refusedCustomPacks: [CustomPackProblem]

    /// Creates a pack catalog snapshot with catalog-wide counts.
    public init(
        packs: [PacksListRow], enabledCount: Int, totalCount: Int, refusedCustomPacks: [CustomPackProblem] = []
    ) {
        self.packs = packs
        self.enabledCount = enabledCount
        self.totalCount = totalCount
        self.refusedCustomPacks = refusedCustomPacks
    }
}

public struct PacksMutationResult: Equatable, Sendable {
    public var changed: [PackID]
    public var enabledCount: Int
    public var totalCount: Int
}

public enum PacksCommandError: Error, Equatable, Sendable {
    case unknownID(SelectionToken)
    case packNotFound(PackID)
    case configUnwritable
    /// `config.toml` exists but cannot be read: refuse to rewrite it from an
    /// empty config, which would discard the owner's pack choices.
    case configUnreadable
    case criticalPatternUncompilable(RuleID)
    /// A named pack, category or preset does not exist; `suggestion` is
    /// the nearest real one.
    case unknownSelection(String, suggestion: String?)
    /// `[packs]` holds lines rv does not read as written. Saving over it
    /// would drop them, so nothing is written until the owner fixes them.
    case configInvalid([PolicyDocumentProblem])
    /// A change made without the owner check would turn a pack off.
    case wouldLoosen
    /// The owner's pack did not load; nothing was changed.
    case customPackRefused(CustomPackProblem)
}

/// In-process packs list / enable / disable for CLI and tests (temp HOME).
public enum PacksFacade {
    public static func list(
        home: HomeDirectory,
        enabledOnly: Bool = false
    ) throws -> PacksListSnapshot {
        let library = try PackLibraries.current(home: home)
        let documents = library.allDocuments(builtIn: try PackRegistry.loadAllDocuments())
        // The same resolution the doors use (including the fail-closed
        // answer for an unreadable config).
        let enabled = try effectiveIDs(home: home)
        // What every door enforces: the owner's packs plus the packs the
        // organization requires (`ManagedGate`), so the listing never shows
        // an enforced pack as off.
        let required = Set(ManagedGate.requiredPacks(home: home))
        let on = Set(enabled).union(required.intersection(Set(documents.map(\.id))))
        var rows = documents.map { doc in
            PacksListRow(
                id: doc.id,
                name: doc.name,
                category: doc.category,
                description: doc.description,
                enabled: on.contains(doc.id),
                requiredByOrganization: required.contains(doc.id),
                safePatternCount: doc.safe.count,
                destructivePatternCount: doc.destructive.count,
                safePatterns: doc.safe,
                destructivePatterns: doc.destructive,
                isCustom: library.isCustom(doc.id)
            )
        }
        rows.sort { $0.id.rawValue < $1.id.rawValue }
        if enabledOnly {
            rows = rows.filter(\.enabled)
        }
        return PacksListSnapshot(
            packs: rows,
            enabledCount: on.intersection(Set(documents.map(\.id))).count,
            totalCount: documents.count,
            refusedCustomPacks: library.custom.refused
        )
    }

    public static func info(home: HomeDirectory, id: PackID) throws -> PacksListRow {
        let snapshot = try list(home: home)
        guard let row = snapshot.packs.first(where: { $0.id == id }) else {
            throw PacksCommandError.packNotFound(id)
        }
        return row
    }

    /// Every spelling `[packs]` and `rv packs enable/disable` accept: pack
    /// ids, categories and presets.
    public static func knownSelections(index: PackIndex) -> [String] {
        Array(Set(index.packIDs.map(\.rawValue)).union(index.categories.keys).union(index.presets.keys)).sorted()
    }

    /// `knownSelections` plus every custom pack in the packs folder, loaded
    /// or refused: a refused pack is reported as refused (its own reason),
    /// never as a `[packs]` mistake that blocks every other change.
    static func knownSelections(library: PackLibrary) -> [String] {
        Array(Set(knownSelections(index: library.index)).union(library.customSelections)).sorted()
    }

    /// What a `[packs]` line may name without being a mistake:
    /// `knownSelections` plus the names rv has retired
    /// (`PackIndex.retiredSelections`).
    static func configSelections(library: PackLibrary) -> [String] {
        Array(Set(knownSelections(library: library)).union(PackIndex.retiredSelections)).sorted()
    }

    /// The owner's custom packs that `[packs]` turns on but that did not
    /// load, each with its reason. Empty when `[packs]` cannot be read.
    public static func refusedEnabledCustomPacks(home: HomeDirectory) -> [CustomPackProblem] {
        guard let library = try? PackLibraries.current(home: home), library.custom.refused.isEmpty == false,
              let config = try? PacksConfigStore.load(home: home)
        else { return [] }
        let on = Set(config.enabled), off = Set(config.disabled)
        return library.custom.refused.filter { problem in
            guard let id = problem.packID?.rawValue else {
                return problem.fileName == CustomPackScan.folderName && on.contains(CustomPack.namespace)
            }
            return (on.contains(id) || on.contains(CustomPack.namespace)) && off.contains(id) == false
        }
    }

    /// `[packs]` lines rv does not read as written; empty when the file is
    /// absent or clean. Throws `configUnreadable` when it cannot be read.
    public static func configProblems(home: HomeDirectory) throws -> [PolicyDocumentProblem] {
        guard let text = try PacksConfigStore.loadText(home: home) else { return [] }
        return PacksConfigStore.problems(
            in: text, known: configSelections(library: try PackLibraries.current(home: home)))
    }

    /// Everything a pack change checks before it asks the owner anything:
    /// every name is a real pack, category or preset (else the nearest
    /// spelling), and `[packs]` reads exactly as written. Writes nothing.
    /// Turning on a custom pack that did not load throws its reason;
    /// turning one off (`enabling` false) is allowed.
    public static func preflight(home: HomeDirectory, ids: [String], enabling: Bool = true) throws {
        let library = try PackLibraries.current(home: home)
        let known = knownSelections(library: library)
        let knownSet = enabling ? Set(known) : Set(known).union(PackIndex.retiredPresets.keys)
        if enabling, let refused = ids.lazy.compactMap({ PackID(validating: $0).flatMap(library.custom.problem(for:)) }).first {
            throw PacksCommandError.customPackRefused(refused)
        }
        for id in ids where knownSet.contains(id) == false {
            throw PacksCommandError.unknownSelection(id, suggestion: PacksConfigStore.nearestSelection(to: id, in: known))
        }
        let problems: [PolicyDocumentProblem]
        do {
            problems = try configProblems(home: home)
        } catch {
            throw PacksCommandError.configUnreadable
        }
        if problems.isEmpty == false { throw PacksCommandError.configInvalid(problems) }
    }

    /// Verb-argument / XPC boundary: raw operator strings become tokens here.
    public static func enable(home: HomeDirectory, ids: [String]) throws -> PacksMutationResult {
        try mutate(home: home, ids: ids, enabling: true, by: .notAsked)
    }

    /// `enable` for a caller that ran no owner check (`rv protect <tool>`,
    /// `rv packs enable`): the same change, refused before anything is
    /// written unless every pack that was on stays on.
    public static func enableTightening(home: HomeDirectory, ids: [String]) throws -> PacksMutationResult {
        let library = try PackLibraries.current(home: home)
        return try mutate(
            home: home, selections: selectionTokens(ids, index: library.index), enabling: true, library: library,
            requireTightening: true, by: .notAsked)
    }

    public static func disable(
        home: HomeDirectory, ids: [String], by authority: borrowing ChangeAuthority
    ) throws -> PacksMutationResult {
        try mutate(home: home, ids: ids, enabling: false, by: authority)
    }

    /// Enables the packs, categories, and presets named by `selections`.
    public static func enable(home: HomeDirectory, selections: [SelectionToken]) throws -> PacksMutationResult {
        try mutate(home: home, selections: selections, enabling: true, by: .notAsked)
    }

    /// Disables the packs, categories, and presets named by `selections`.
    public static func disable(
        home: HomeDirectory, selections: [SelectionToken], by authority: borrowing ChangeAuthority
    ) throws -> PacksMutationResult {
        try mutate(home: home, selections: selections, enabling: false, by: authority)
    }

    /// The packs in force at `now`: `[packs]`, less the ones the owner
    /// turned off for now (`guard.packs_off`). A `config.json` rv can't
    /// read turns nothing off.
    public static func effectiveIDs(home: HomeDirectory, now: Date = Date()) throws -> [PackID] {
        let off = GuardConfig.read(home: home).packsOff(at: now)
        let configured = try configuredIDs(home: home)
        return off.isEmpty ? configured : configured.filter { off[$0] == nil }
    }

    /// The packs `[packs]` turns on, whatever is off for now.
    public static func configuredIDs(home: HomeDirectory) throws -> [PackID] {
        // Only a definitely-absent file means day-one; a stat failure such as
        // EACCES on a parent directory takes the fail-closed branch below.
        if PacksConfigStore.isAbsent(home: home) {
            return dayOnePackIDs
        }
        let index = try PackLibraries.current(home: home).index
        let config: PacksConfig
        do {
            config = try PacksConfigStore.load(home: home)
        } catch {
            // The file exists but cannot be read (permissions, invalid
            // UTF-8). Falling back to the day-one defaults would silently
            // drop every pack the owner enabled, at every door, without an
            // owner action. Fail closed: every bundled pack, until the owner
            // repairs the file (`rv doctor` reports the packs as broken, and
            // `rv packs enable/disable` refuse to overwrite it).
            return PackSet.order(Set(index.packIDs), index: index)
        }
        return try PackSet.effectiveOrdered(
            enabled: configTokens(config.enabled, index: index),
            disabled: configTokens(config.disabled, index: index),
            index: index
        )
    }

    public static func makeCatalog(home: HomeDirectory) throws -> PackCatalog {
        let index = try PackLibraries.current(home: home).index
        let enabled = Set(try effectiveIDs(home: home))
        return PackCatalog.make(enabled: enabled, index: index)
    }

    /// The no-owner gate: every pack that was on must stay on. Today's
    /// enable path only adds packs and drops disables (`effectiveOrdered`
    /// is defaults ∪ enabled − disabled), so this never fires on real data;
    /// it keeps a later change to that rule from loosening without the owner.
    static func requireTightens(from before: Set<PackID>, to planned: Set<PackID>) throws {
        guard planned.isSuperset(of: before) else { throw PacksCommandError.wouldLoosen }
    }

    private static func mutate(
        home: HomeDirectory, ids: [String], enabling: Bool, by authority: borrowing ChangeAuthority
    ) throws -> PacksMutationResult {
        let library = try PackLibraries.current(home: home)
        return try mutate(
            home: home,
            selections: enabling ? selectionTokens(ids, index: library.index) : configTokens(ids, index: library.index),
            enabling: enabling,
            library: library,
            by: authority
        )
    }

    private static func mutate(
        home: HomeDirectory,
        selections: [SelectionToken],
        enabling: Bool,
        by authority: borrowing ChangeAuthority
    ) throws -> PacksMutationResult {
        try mutate(
            home: home, selections: selections, enabling: enabling, library: PackLibraries.current(home: home),
            by: authority)
    }

    private static func mutate(
        home: HomeDirectory,
        selections: [SelectionToken],
        enabling: Bool,
        library: PackLibrary,
        requireTightening: Bool = false,
        by authority: borrowing ChangeAuthority
    ) throws -> PacksMutationResult {
        let index = library.index
        let expansion: Set<PackID>
        do {
            expansion = try PackSet.expand(selections, index: index, rejectUnknown: true)
        } catch PackSetError.unknownID(let token) {
            throw PacksCommandError.unknownID(token)
        }

        var config: PacksConfig
        let problems: [PolicyDocumentProblem]
        do {
            config = try PacksConfigStore.load(home: home)
            problems = try PacksConfigStore.loadText(home: home)
                .map { PacksConfigStore.problems(in: $0, known: configSelections(library: library)) } ?? []
        } catch {
            throw PacksCommandError.configUnreadable
        }
        // Rewriting `[packs]` keeps only what parse read: a misspelt key
        // or entry would vanish with no word to the owner.
        if problems.isEmpty == false { throw PacksCommandError.configInvalid(problems) }
        let before = Set(
            try PackSet.effectiveOrdered(
                enabled: configTokens(config.enabled, index: index),
                disabled: configTokens(config.disabled, index: index),
                index: index
            )
        )

        if enabling {
            // PLAN #16 / phase-2: critical/high ICU miss → typed error, no config write.
            try PackEnableCompileGate.assertBlockingPatternsCompile(packIDs: expansion, library: library)

            // On means on now: a pack off for an hour comes back too.
            do {
                try PackPauseStore(home: home).clear(expansion)
            } catch ProtectionWriteError.unrecorded(let refusal) {
                throw refusal
            } catch {
                throw PacksCommandError.configUnwritable
            }
            // Persist operator tokens (pack / category / preset); expand at read time.
            config.enabled = mergeUnique(config.enabled, selections.map(\.rawValue))
            config.disabled = config.disabled.filter { token in
                let tokenExpansion =
                    (try? PackSet.expand(configTokens([token], index: index), index: index))
                    ?? []
                return tokenExpansion.isDisjoint(with: expansion)
            }
        } else {
            // Drop exact enabled tokens that the operator named; persist disables after expand.
            let named = Set(selections.map(\.rawValue))
            config.enabled = config.enabled.filter { !named.contains($0) }
            config.disabled = mergeUnique(config.disabled, selections.map(\.rawValue))
        }

        if requireTightening {
            let planned = Set(
                try PackSet.effectiveOrdered(
                    enabled: configTokens(config.enabled, index: index),
                    disabled: configTokens(config.disabled, index: index),
                    index: index
                )
            )
            try requireTightens(from: before, to: planned)
        }

        do {
            try PacksConfigStore.save(config, home: home, by: authority)
        } catch let unrecorded as ConfigChangeUnrecorded {
            throw unrecorded
        } catch OwnerConfigWriteError.unreadable {
            throw PacksCommandError.configUnreadable
        } catch {
            throw PacksCommandError.configUnwritable
        }

        let after = try PackSet.effectiveOrdered(
            enabled: configTokens(config.enabled, index: index),
            disabled: configTokens(config.disabled, index: index),
            index: index
        )
        let afterSet = Set(after)
        let changed: [PackID]
        if enabling {
            changed = afterSet.subtracting(before).sorted { $0.rawValue < $1.rawValue }
        } else {
            changed = before.subtracting(afterSet).sorted { $0.rawValue < $1.rawValue }
        }
        return PacksMutationResult(
            changed: changed,
            enabledCount: after.count,
            totalCount: index.packCount
        )
    }

    /// Every pack a name turns off: a pack id is itself, a category or a
    /// preset is the packs in it now, in catalog order. A loosen proposal
    /// (F2) names each of these packs, never the category or preset, so the
    /// owner approves exactly the packs that go off and a pack added to the
    /// category later is not turned off by an old approval.
    public static func packIDs(named names: [String], home: HomeDirectory? = nil) throws -> [PackID] {
        let index = try PackLibraries.current(home: home).index
        let expansion: Set<PackID>
        do {
            expansion = try PackSet.expand(configTokens(names, index: index), index: index, rejectUnknown: true)
        } catch PackSetError.unknownID(let token) {
            throw PacksCommandError.unknownID(token)
        }
        return PackSet.order(expansion, index: index)
    }

    /// `[packs]` names, and those `rv packs disable` takes: a retired preset
    /// reads as the packs it held (`PackIndex.retiredPresets`).
    private static func configTokens(_ raws: [String], index: PackIndex) -> [SelectionToken] {
        raws.flatMap { raw in
            PackIndex.retiredPresets[raw]?.map(SelectionToken.id) ?? SelectionToken.tokens(from: raw, index: index)
        }
    }

    private static func selectionTokens(_ raws: [String], index: PackIndex) -> [SelectionToken] {
        raws.flatMap { SelectionToken.tokens(from: $0, index: index) }
    }

    private static func mergeUnique(_ base: [String], _ extra: [String]) -> [String] {
        var seen = Set(base)
        var out = base
        for item in extra.sorted() where !seen.contains(item) {
            out.append(item)
            seen.insert(item)
        }
        return out
    }
}
