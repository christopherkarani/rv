import Foundation
import RVDomain
import RVHistory

public enum PolicyDocumentLayer: Sendable, Equatable {
    case machine
    case repo
}

public enum PolicyWorkspaceError: Error, Sendable, Equatable {
    case missingLayer(PolicyDocumentLayer)
}

/// Session that owns machine (`~/.config/rv` or a config dir) and optional repo policy documents.
///
/// Missing files are empty. Nil HOME skips the machine layer and still loads repo, matching
/// `GatedEvaluate.loadTypedRules`. Writes need an explicit layer root.
public struct PolicyWorkspace: Sendable {
    public struct ShowSnapshot: Equatable, Sendable, Codable {
        public var builtin: [TypedRule]
        public var machine: [TypedRule]
        public var repo: [TypedRule]

        public init(
            builtin: [TypedRule] = [],
            machine: [TypedRule] = [],
            repo: [TypedRule] = []
        ) {
            self.builtin = builtin
            self.machine = machine
            self.repo = repo
        }
    }

    public var home: HomeDirectory?
    public var workspace: URL?
    private var configDirectoryOverride: URL?

    public init(home: HomeDirectory?, workspace: URL? = nil) {
        self.home = home
        self.workspace = workspace
        self.configDirectoryOverride = nil
    }

    /// Pin persist and other callers that already have `$HOME/.config/rv` (or a test dir).
    public init(configDirectory: URL, workspace: URL? = nil) {
        self.home = nil
        self.workspace = workspace
        self.configDirectoryOverride = configDirectory
    }

    public func loadMachineDocument() throws -> PolicyDocument {
        guard let directory = machineDirectory else {
            return PolicyDocument()
        }
        return try TypedRuleStore(baseDirectory: directory).loadMachineDocument()
    }

    public func loadRepoDocument() throws -> PolicyDocument {
        guard let workspace else {
            return PolicyDocument()
        }
        return try repoStore(workspace: workspace).loadRepoDocument(workspace: workspace)
    }

    public func loadLayers(builtin: [TypedRule] = [], now: Date) throws -> ShowSnapshot {
        ShowSnapshot(
            builtin: builtin,
            machine: try loadMachineDocument().typedRules(origin: .machine, at: now),
            repo: try loadRepoDocument().typedRules(origin: .repo, at: now)
        )
    }

    /// Each layer file that does not load (machine first), with the line,
    /// key and fix for a parse error. Read-only; for error messages after a
    /// load already failed.
    public func documentFailures() -> [PolicyFileFailure] {
        var failures: [PolicyFileFailure] = []
        if let directory = machineDirectory,
            let failure = TypedRuleStore(baseDirectory: directory).machineDocumentFailure()
        {
            failures.append(failure)
        }
        if let workspace, let failure = repoStore(workspace: workspace).repoDocumentFailure(workspace: workspace) {
            failures.append(failure)
        }
        return failures
    }

    /// Merged typed rules. The owner's policy ceiling goes last as a
    /// restrict-only overlay, so its deny and ask rules hold whatever the
    /// layers say, at O(rules) per action. An unreadable or invalid ceiling
    /// throws `PolicyCeilingError.invalidFile`, so the door fails closed as
    /// for an invalid `policy.toml`.
    public func loadEffectiveRules(builtin: [TypedRule] = [], now: Date) throws -> [TypedRule] {
        try loadEffective(builtin: builtin, now: now).rules
    }

    /// `loadEffectiveRules`, with the organization's shell rules (the signed
    /// managed policy's `shell.rules`, F5) merged last beside the ceiling:
    /// restrict-only, so no machine or repo rule can loosen one.
    public func loadEffectiveRules(
        builtin: [TypedRule] = [], organization: [TypedRule], now: Date
    ) throws -> [TypedRule] {
        try loadEffective(builtin: builtin, organization: organization, now: now).rules
    }

    /// One step of `loadEffective`, in the order it runs.
    enum LoadStep {
        case machine, repo, ceiling
    }

    /// The documents `loadEffectiveRules` reads and the rules it merges.
    struct EffectiveLoad {
        var machine: PolicyDocument
        var repo: PolicyDocument
        var ceiling: PolicyCeiling?
        var rules: [TypedRule]
    }

    /// The only typed-policy load: evaluation (via `loadEffectiveRules`) and
    /// `loadStatus` both run it. `entering` names each step before it runs,
    /// so a throw belongs to the last step named.
    func loadEffective(
        builtin: [TypedRule] = [],
        organization: [TypedRule] = [],
        now: Date,
        entering: (LoadStep) -> Void = { _ in }
    ) throws -> EffectiveLoad {
        entering(.machine)
        let machine = try loadMachineDocument()
        entering(.repo)
        let repo = try loadRepoDocument()
        entering(.ceiling)
        let ceiling = try loadCeiling()
        let rules = TypedRuleStore.merge(
            builtin: builtin,
            machine: machine.typedRules(origin: .machine, at: now),
            repo: repo.typedRules(origin: .repo, at: now),
            ceiling: (ceiling?.typedRules ?? []) + organization.filter { $0.verdict != .allow }
        )
        return EffectiveLoad(machine: machine, repo: repo, ceiling: ceiling, rules: rules)
    }

    /// Why the step that failed refused its file, by the same reader. Run
    /// only after a failure, so a file changed in between can read as nil.
    private func problem(at step: LoadStep) -> PolicyLoadStatus.Problem? {
        switch step {
        case .machine:
            return machineDirectory.flatMap { TypedRuleStore(baseDirectory: $0).machineDocumentProblem() }
        case .repo:
            return workspace.flatMap { repoStore(workspace: $0).repoDocumentProblem(workspace: $0) }
        case .ceiling:
            return machineDirectory.flatMap { PolicyCeilingStore(configDirectory: $0).problem() }
        }
    }

    /// What evaluation loads here right now, from the same `loadEffective`.
    /// Reads only; takes no lock and never consults the revision log
    /// (evaluation does not either). A failed load is reported, never
    /// replaced by an earlier policy: evaluation fails closed on it.
    /// `organization` is what evaluation merges too (`loadEffectiveRules`).
    public func loadStatus(organization: [TypedRule] = [], now: Date) -> PolicyLoadStatus {
        var step = LoadStep.machine
        let location = (configDirectory: machineDirectory?.path, workspace: workspace?.path)
        let load: EffectiveLoad
        do {
            load = try loadEffective(organization: organization, now: now) { step = $0 }
        } catch {
            let failure: PolicyLoadStatus.Failure = switch step {
            case .machine: .machineInvalid
            case .repo: .repoInvalid
            case .ceiling: .ceilingInvalid
            }
            return .failed(
                failure, problem: problem(at: step),
                configDirectory: location.configDirectory, workspace: location.workspace)
        }
        func layer(_ document: PolicyDocument) -> PolicyLoadStatus.Layer {
            PolicyLoadStatus.Layer(
                hash: PolicyRevisionIdentity.hash(document),
                ruleCount: document.rules.count,
                exceedsCeiling: load.ceiling.map { $0.check(document, at: now).isContained == false } ?? false)
        }
        return .loaded(
            PolicyLoadStatus.Loaded(
                machine: machineDirectory == nil ? nil : layer(load.machine),
                repo: workspace == nil ? nil : layer(load.repo),
                ceilingRuleCount: load.ceiling?.rules.count,
                effectiveRuleCount: load.rules.count),
            configDirectory: location.configDirectory,
            workspace: location.workspace)
    }

    /// Replaces the owner's ceiling. Under the machine policy locks, the
    /// live machine layer is re-checked against the new ceiling (a layer
    /// that asks where it denies is refused with the witness), then
    /// `ceiling.toml` is written and one revision line appended.
    public func replaceCeiling(
        _ ceiling: PolicyCeiling, now: Date, by authority: borrowing ChangeAuthority
    ) throws {
        guard let directory = machineDirectory else {
            throw PolicyWorkspaceError.missingLayer(.machine)
        }
        try TypedRuleStore(baseDirectory: directory).withMachineLocked { machine in
            try ceiling.requireContained(machine, at: now)
            try PolicyCeilingStore(configDirectory: directory).commitLocked(
                ceiling, recordedAt: now, by: authority)
        }
    }

    /// The owner's ceiling, or nil when none is set or there is no machine
    /// directory to hold one. Throws `PolicyCeilingError.invalidFile` for a
    /// ceiling file that exists but does not parse.
    public func loadCeiling() throws -> PolicyCeiling? {
        guard let directory = machineDirectory else { return nil }
        return try PolicyCeilingStore(configDirectory: directory).load()
    }

    /// Machine + repo **document** fields only. Does not read `config.json`.
    /// A layer that does not load adds no level: the overlay degrades
    /// (`OptionalOverlayDegradeTests`), and the same invalid file already
    /// fails evaluation closed (`GatedEvaluateTypedRuleLoadTests`).
    public func documentSafetyLevel() -> SafetyLevel? {
        let machine = (try? loadMachineDocument())?.safetyLevel // swallow: see above
        let repo = (try? loadRepoDocument())?.safetyLevel // swallow: see above
        if machine == .strict || repo == .strict {
            return .strict
        }
        if machine == .normal || repo == .normal {
            return .normal
        }
        return nil
    }

    /// Machine + repo **document** `secret.allow_paths` only. Does not read `config.json`.
    public func documentAllowPaths() -> SecretAllowPathSet {
        // swallow: a layer that does not load adds no allow paths, so fewer secrets are allowed
        let machine = (try? loadMachineDocument())?.allowPaths ?? []
        // swallow: as above
        let repo = (try? loadRepoDocument())?.allowPaths ?? []
        return SecretAllowPaths.merge(machine: machine, repo: repo)
    }

    /// Revision log for one layer, oldest first. Missing log is empty.
    public func listRevisions(layer: PolicyDocumentLayer) throws -> [PolicyRevision] {
        switch layer {
        case .machine:
            guard let directory = machineDirectory else {
                throw PolicyWorkspaceError.missingLayer(.machine)
            }
            return try TypedRuleStore(baseDirectory: directory).listMachineRevisions()
        case .repo:
            guard let workspace else {
                throw PolicyWorkspaceError.missingLayer(.repo)
            }
            return try revisionRepoStore(workspace: workspace)
                .listRepoRevisions(workspace: workspace)
        }
    }

    /// What `resetMachineLog` would start the machine history over from.
    public struct MachineLogReset: Sendable, Equatable {
        public let condition: MachineLogCondition
        /// `policy.toml` as it loads now; it becomes r1.
        public let document: PolicyDocument
    }

    /// Read-only. Throws `invalidFile` when `policy.toml` does not load.
    public func previewMachineLogReset() throws -> MachineLogReset {
        let store = try machineStoreForLog()
        return MachineLogReset(
            condition: try store.machineLogCondition(), document: try store.loadMachineDocument())
    }

    /// Starts the machine revision log over at r1 from the document
    /// `preview` showed. Refuses `headChanged`, with nothing written, when
    /// the document or the log moved since.
    public func resetMachineLog(_ preview: MachineLogReset, by authority: borrowing ChangeAuthority) throws {
        try machineStoreForLog()
            .reinitializeMachineLog(sealing: PolicyRevisionIdentity.hash(preview.document), by: authority)
    }

    private func machineStoreForLog() throws(PolicyWorkspaceError) -> TypedRuleStore {
        guard let directory = machineDirectory else { throw .missingLayer(.machine) }
        return TypedRuleStore(baseDirectory: directory)
    }

    /// Rollback re-submits an earlier revision's document as a new head.
    /// The log is append-only: earlier lines are never rewritten. Restores
    /// that drop a live deny or ask, relax a surviving predicate's verdict,
    /// downgrade the safety level, or widen secret exemptions refuse with
    /// `blockedByFindings` before anything is written. Dropping an allow
    /// still succeeds. The gate compares the live policy file.
    /// `expected` (from a preview) makes the rollback refuse `headChanged`
    /// when the layer's head or the target moved since that preview. It is
    /// a required argument; it binds only as tightly as the preview it came
    /// from. Like every layer save, the restored document must stay within
    /// the owner's policy ceiling: one that asks where the ceiling denies,
    /// or an invalid `ceiling.toml`, refuses with `PolicyCeilingError`
    /// under the write lock, with nothing written.
    public func rollback(
        layer: PolicyDocumentLayer,
        to revision: Int,
        expected: PolicyRollbackBinding,
        now: Date,
        by authority: borrowing ChangeAuthority
    ) throws -> PolicyRevision {
        let admit = { (document: PolicyDocument) in try admitWithinCeiling(document, at: now) }
        switch layer {
        case .machine:
            guard let directory = machineDirectory else {
                throw PolicyWorkspaceError.missingLayer(.machine)
            }
            return try TypedRuleStore(baseDirectory: directory)
                .rollbackMachine(to: revision, expected: expected, admit: admit, by: authority)
        case .repo:
            guard let workspace else {
                throw PolicyWorkspaceError.missingLayer(.repo)
            }
            return try revisionRepoStore(workspace: workspace)
                .rollbackRepo(to: revision, workspace: workspace, expected: expected, admit: admit, by: authority)
        }
    }

    /// The ceiling check `mergeIncoming` runs on a save, for rollback.
    private func admitWithinCeiling(_ document: PolicyDocument, at now: Date) throws {
        try loadCeiling()?.requireContained(document, at: now)
    }

    /// A layer rollback preview plus the effective rules before and after.
    /// `currentEffective` is nil when a live layer file does not parse;
    /// `restoredEffective` is nil when the other layer's file does not.
    /// `liveHash` is the live layer document's identity (nil: unparseable).
    /// Both effective sets include the owner's policy ceiling (nil when
    /// `ceiling.toml` is invalid). `ceilingRefusal` is why `rollback` would
    /// refuse the restored document against that ceiling, or nil.
    public struct RollbackPreview: Sendable, Equatable {
        public var layer: PolicyDocumentLayer
        public var target: PolicyRevision
        public var head: PolicyRevision
        public var liveParses: Bool
        public var liveHash: String?
        public var risk: PolicyDiffRiskReport
        public var currentEffective: [TypedRule]?
        public var restoredEffective: [TypedRule]?
        public var ceilingRefusal: PolicyCeilingError?

        /// Restoring would change nothing: the target is the head and the
        /// live file already holds that content.
        public var isNoOp: Bool {
            target.hash == head.hash && liveHash == target.hash
        }
    }

    /// Read-only: what `rollback(layer:to:)` would restore and whether its
    /// gate would refuse. Writes nothing; same errors as the rollback.
    public func previewRollback(
        layer: PolicyDocumentLayer,
        to revision: Int,
        builtin: [TypedRule] = [],
        organization: [TypedRule] = [],
        now: Date
    ) throws -> RollbackPreview {
        let preview: PolicyRollbackPreview
        switch layer {
        case .machine:
            guard let directory = machineDirectory else {
                throw PolicyWorkspaceError.missingLayer(.machine)
            }
            preview = try TypedRuleStore(baseDirectory: directory).previewMachineRollback(to: revision)
        case .repo:
            guard let workspace else {
                throw PolicyWorkspaceError.missingLayer(.repo)
            }
            preview = try revisionRepoStore(workspace: workspace)
                .previewRepoRollback(to: revision, workspace: workspace)
        }
        let restoredRules = preview.target.document.typedRules(origin: layer == .machine ? .machine : .repo, at: now)
        let otherRules: [TypedRule]?
        switch layer {
        case .machine:
            otherRules = try Self.nilWhenUnparseable { try loadRepoDocument().typedRules(origin: .repo, at: now) }
        case .repo:
            otherRules = try Self.nilWhenUnparseable { try loadMachineDocument().typedRules(origin: .machine, at: now) }
        }
        // An invalid ceiling.toml leaves both effective sets unavailable
        // and refuses the save, as for an unparseable layer.
        var ceiling: PolicyCeiling?
        var ceilingRefusal: PolicyCeilingError?
        do {
            ceiling = try loadCeiling()
        } catch PolicyCeilingError.invalidFile {
            ceilingRefusal = .invalidFile
        }
        if let ceiling {
            do {
                try ceiling.requireContained(preview.target.document, at: now)
            } catch let error as PolicyCeilingError {
                ceilingRefusal = error
            }
        }
        let ceilingParses = ceilingRefusal != .invalidFile
        let ceilingRules = (ceiling?.typedRules ?? []) + organization.filter { $0.verdict != .allow }
        let restoredEffective = ceilingParses == false ? nil : otherRules.map { other in
            layer == .machine
                ? TypedRuleStore.merge(builtin: builtin, machine: restoredRules, repo: other, ceiling: ceilingRules)
                : TypedRuleStore.merge(builtin: builtin, machine: other, repo: restoredRules, ceiling: ceilingRules)
        }
        return RollbackPreview(
            layer: layer,
            target: preview.target,
            head: preview.head,
            liveParses: preview.live != nil,
            liveHash: preview.live.map(PolicyRevisionIdentity.hash),
            risk: preview.risk,
            currentEffective: try Self.nilWhenUnparseable {
                try loadEffectiveRules(builtin: builtin, organization: organization, now: now)
            },
            restoredEffective: restoredEffective,
            ceilingRefusal: ceilingRefusal
        )
    }

    /// An unparseable policy file (`invalidFile`) is a state the preview
    /// reports, since rollback is its repair path; any other failure
    /// (lock, I/O) propagates instead of reading as "unavailable".
    private static func nilWhenUnparseable<T>(_ load: () throws -> T) throws -> T? {
        do {
            return try load()
        } catch TypedRuleStoreError.invalidFile {
            return nil // swallow: the preview reports nil as unavailable, never as no rules
        } catch PolicyCeilingError.invalidFile {
            return nil // swallow: as above
        }
    }

    /// Returns the saved layer document.
    @discardableResult
    public func upsert(
        _ rule: PolicyDocumentRule, layer: PolicyDocumentLayer, now: Date, by authority: borrowing ChangeAuthority
    ) throws -> PolicyDocument {
        try mergeIncoming(PolicyDocument(rules: [rule]), layer: layer, now: now, by: authority)
    }

    /// The layer as `mergeIncoming` would leave it now. Writes nothing.
    public func previewMerge(
        _ incoming: PolicyDocument, layer: PolicyDocumentLayer, now: Date
    ) throws -> PolicyDocument {
        Self.merge(incoming, into: try loadWritableDocument(layer), now: now)
    }

    /// Merges `incoming` rules into the layer and saves it. The load, merge,
    /// and write run under the store's save locks, so concurrent merges on
    /// one layer serialize and none is lost.
    public func mergeIncoming(
        _ incoming: PolicyDocument, layer: PolicyDocumentLayer, now: Date, by authority: borrowing ChangeAuthority
    ) throws -> PolicyDocument {
        // A save that would leave the layer asking where the ceiling denies
        // writes nothing. The ceiling is read under the save lock, so a
        // machine save serializes with `replaceCeiling`.
        try updateDocument(layer: layer, by: authority) { existing in
            let merged = Self.merge(incoming, into: existing, now: now)
            try loadCeiling()?.requireContained(merged, at: now)
            return merged
        }
    }

    private static func merge(
        _ incoming: PolicyDocument, into existing: PolicyDocument, now: Date
    ) -> PolicyDocument {
        var merged = existing
        merged.rules = PolicyDocumentTOML.mergeLayer(existing: existing.rules, incoming: incoming.rules, now: now)
        return merged
    }

    private var machineDirectory: URL? {
        configDirectoryOverride ?? home.map(RVPolicyPaths.configDirectory(home:))
    }

    private func repoStore(workspace: URL) -> TypedRuleStore {
        TypedRuleStore(baseDirectory: machineDirectory ?? workspace)
    }

    /// Store for repo revision-log operations. The repo log's only
    /// integrity beyond its unkeyed hashes is its location in the machine
    /// config directory, outside the workspace a caged writer controls.
    /// Without a machine directory the fallback would place
    /// `repo-revisions-*.jsonl` inside that workspace, where rollback
    /// targets are forgeable by construction — refuse instead. Plain
    /// document reads keep the `repoStore` fallback: they never touch
    /// the log.
    private func revisionRepoStore(workspace: URL) throws -> TypedRuleStore {
        guard let directory = machineDirectory else {
            throw PolicyWorkspaceError.missingLayer(.machine)
        }
        return TypedRuleStore(baseDirectory: directory)
    }

    /// `rv rule` saves `rule` in one critical section: the plan
    /// (`RuleSaving.plan`) is made on the live layer under the save lock,
    /// so the rule it displaced is the one the write replaced. A plan that
    /// saves nothing writes nothing. Returns what happened, with the
    /// revision the save created when the log names it (nil when another
    /// save got in first, so no undo can be tied to it). Only the owner's
    /// word saves the rule for good; on any other it is an agent's rule,
    /// which ends on its own.
    public func saveRule(
        _ rule: PolicyDocumentRule, layer: PolicyDocumentLayer, now: Date, by authority: borrowing ChangeAuthority
    ) throws -> RuleSaveResult {
        let confirmed = authority.isOwner
        var planned: RuleSavePlan = .alreadyOn
        // The other layer, for the cooldown only: an agent's rule that
        // ended there counts as well. A missing layer reads as empty; one
        // that does not load throws, so an agent's save never skips a
        // cooldown rv cannot see.
        let elsewhere: [PolicyDocumentRule]
        if confirmed {
            elsewhere = []
        } else {
            do {
                elsewhere = try loadWritableDocument(layer == .machine ? .repo : .machine).rules
            } catch PolicyWorkspaceError.missingLayer {
                elsewhere = []
            }
        }
        let saved: PolicyDocument
        do {
            saved = try updateDocument(layer: layer, by: authority) { existing in
                planned = RuleSaving.plan(
                    rule, into: existing.rules, elsewhere: elsewhere, confirmed: confirmed, now: now)
                guard case .save(let rules, _, _) = planned else { throw RuleSaveStop() }
                var next = existing
                next.rules = rules
                try loadCeiling()?.requireContained(next, at: now)
                return next
            }
        } catch is RuleSaveStop {
            switch planned {
            case .alreadyOn: return .alreadyOn
            case .ownerDecides(let wait): return .ownerDecides(wait)
            case .save: throw PolicyWorkspaceError.missingLayer(layer)
            }
        }
        guard case .save(_, let savedRule, let displaced) = planned else { return .alreadyOn }
        let hash = PolicyRevisionIdentity.hash(saved)
        // swallow: the revision number is display only; nil prints none
        let head = try? revisions(layer).last
        let revision = head.flatMap { $0.hash == hash ? $0.revision : nil }
        return .saved(RuleSaveResult.Saved(
            rule: savedRule, displaced: displaced, document: saved, revision: revision, hash: hash))
    }

    /// What the owner does to one live rule of theirs: `rv rule keep <id>`
    /// makes an agent's rule that would end on its own permanent;
    /// `rv protect "<sentence>" off` takes back the live rule with that
    /// predicate and verdict (a stop or an ask, never an allow, which
    /// removing would tighten through another door).
    public enum LiveRuleChange: Sendable, Equatable {
        case keep(RuleID)
        case remove(predicate: PolicyPredicate, verdict: TypedRuleVerdict)
    }

    /// Applies `change` to the layer. Nil when no live rule matches
    /// (nothing is written then). Both changes loosen what an agent's rule
    /// promised, so they need the owner.
    public func changeLiveRule(
        _ change: LiveRuleChange, layer: PolicyDocumentLayer, now: Date, by authority: borrowing ChangeAuthority
    ) throws -> PolicyDocumentRule? {
        if case .remove(_, .allow) = change { return nil }
        var changed: PolicyDocumentRule?
        do {
            _ = try updateDocument(layer: layer, by: authority) { existing in
                var next = existing
                switch change {
                case .keep(let id):
                    guard let index = existing.rules.firstIndex(where: {
                        $0.id == id && $0.expiresAt != nil && $0.isLive(at: now)
                    }) else { throw RuleSaveStop() }
                    next.rules[index].expiresAt = nil
                    changed = next.rules[index]
                case .remove(let predicate, let verdict):
                    guard let index = existing.rules.firstIndex(where: {
                        $0.predicate == predicate && $0.verdict == verdict && $0.isLive(at: now)
                    }) else { throw RuleSaveStop() }
                    changed = next.rules.remove(at: index)
                    try loadCeiling()?.requireContained(next, at: now)
                }
                return next
            }
        } catch is RuleSaveStop {
            return nil // swallow: thrown above when no live rule matched; nothing was written
        }
        return changed
    }

    /// What `rv rule undo` would do, read from the layer's revision log,
    /// never from the caller: `revision` must still be the head, its hash
    /// `hash`, and that revision must be the save that added `rule` to the
    /// one before it and changed nothing else. The rule it displaced comes
    /// from the earlier revision; an allow is never put back.
    public func planRuleUndo(
        _ rule: PolicyDocumentRule, revision: Int, hash: String, layer: PolicyDocumentLayer, now: Date
    ) throws -> RuleUndoPlan {
        let history = try revisions(layer)
        guard let head = history.last, head.revision == revision, head.hash == hash else {
            throw RuleUndoRefusal.notTheLastSave
        }
        let before = history.dropLast().last?.document ?? PolicyDocument()
        let previous = before.rules.first { $0.predicate == rule.predicate }
        var expected = before
        expected.rules = before.rules.filter { $0.predicate != rule.predicate } + [rule]
        guard head.document.rules.contains(rule), before.rules.contains(rule) == false,
              PolicyRevisionIdentity.hash(expected) == head.hash
        else { throw RuleUndoRefusal.notTheLastSave }
        let restore = previous.flatMap { $0.verdict != .allow && $0.isLive(at: now) ? $0 : nil }
        return RuleUndoPlan(rule: rule, restore: restore, droppedAllow: previous?.verdict == .allow, hash: hash)
    }

    /// Applies `plan` under the save lock, only while the layer still
    /// hashes to the revision the plan read.
    @discardableResult
    public func applyRuleUndo(
        _ plan: RuleUndoPlan, layer: PolicyDocumentLayer, by authority: borrowing ChangeAuthority
    ) throws -> PolicyDocument {
        try updateDocument(layer: layer, by: authority) { existing in
            guard PolicyRevisionIdentity.hash(existing) == plan.hash,
                  let index = existing.rules.firstIndex(of: plan.rule)
            else { throw RuleUndoRefusal.notTheLastSave }
            var next = existing
            if let restore = plan.restore {
                next.rules[index] = restore
            } else {
                next.rules.remove(at: index)
            }
            return next
        }
    }

    private func revisions(_ layer: PolicyDocumentLayer) throws -> [PolicyRevision] {
        switch layer {
        case .machine:
            guard let directory = machineDirectory else { throw PolicyWorkspaceError.missingLayer(.machine) }
            return try TypedRuleStore(baseDirectory: directory).listMachineRevisions()
        case .repo:
            guard let workspace else { throw PolicyWorkspaceError.missingLayer(.repo) }
            return try revisionRepoStore(workspace: workspace).listRepoRevisions(workspace: workspace)
        }
    }

    private func loadWritableDocument(_ layer: PolicyDocumentLayer) throws -> PolicyDocument {
        switch layer {
        case .machine:
            guard machineDirectory != nil else {
                throw PolicyWorkspaceError.missingLayer(.machine)
            }
            return try loadMachineDocument()
        case .repo:
            guard workspace != nil else {
                throw PolicyWorkspaceError.missingLayer(.repo)
            }
            return try loadRepoDocument()
        }
    }

    private func updateDocument(
        layer: PolicyDocumentLayer,
        by authority: borrowing ChangeAuthority,
        _ transform: (PolicyDocument) throws -> PolicyDocument
    ) throws -> PolicyDocument {
        switch layer {
        case .machine:
            guard let directory = machineDirectory else {
                throw PolicyWorkspaceError.missingLayer(.machine)
            }
            return try TypedRuleStore(baseDirectory: directory).updateMachine(by: authority, transform)
        case .repo:
            guard let workspace else {
                throw PolicyWorkspaceError.missingLayer(.repo)
            }
            return try revisionRepoStore(workspace: workspace)
                .updateRepo(workspace: workspace, by: authority, transform)
        }
    }
}
