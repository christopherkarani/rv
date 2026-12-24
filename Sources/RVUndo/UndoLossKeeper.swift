import RVDomain

/// Keeps what a command would delete or write over (`UndoTarget.losses`):
/// one file copy of what is inside the project, one of the files outside
/// it, and the project's unsaved work when any file of it may be lost. A
/// command with nothing there to lose writes nothing.
struct UndoLossKeeper {
    let store: UndoStore
    let budget: UndoBudget
    let secrets: SecretPathCatalog
    let temporary: [String]
    /// Keeps the unsaved work of the repository it is given.
    let keepUnsaved: (String) -> UndoManifest

    /// The copy that misses something, else the one of what is inside the
    /// project, else the one there is.
    func keep(_ losses: CommandLosses, manifest start: UndoManifest, cwd: String) -> UndoManifest {
        let project = UndoRepository.project(from: cwd)
        // With no project, what is below the agent's own folder belongs to it.
        let root = project ?? UndoKeeper.realPath(cwd) ?? cwd
        var finder = UndoLossFinder(root: root, deadline: budget.deadline)
        finder.maxEntries = budget.maxEntries
        finder.temporary = temporary
        var manifest = start
        manifest.repoRoot = root
        var repository: String?
        do throws(UndoSkip) {
            try finder.find(losses)
            if finder.needsWholeProject {
                repository = usableRepository(at: root)
                if repository == nil { try finder.addEverything() }
            }
        } catch {
            // Half of what it would lose is no way back.
            return record(manifest, plan: [], replaced: [], notes: [error.note])
        }
        var kept: [UndoManifest] = []
        let plan = finder.deleted + finder.replaced
        if plan.isEmpty == false || finder.notes.isEmpty == false {
            kept.append(record(manifest, plan: plan, replaced: finder.replaced, notes: finder.notes))
        }
        if finder.outside.isEmpty == false {
            var outside = start
            outside.id = UndoStore.makeID(now: start.createdAt)
            kept.append(UndoOutside.keep(
                finder.outside, manifest: outside, store: store, deadline: budget.deadline, maxBytes: budget.maxBytes,
                maxEntries: budget.maxEntries, clones: budget.clones, secrets: secrets, repository: project, cwd: cwd,
                keepsWhatFits: true))
        }
        if let repository { kept.append(keepUnsaved(repository)) }
        manifest.notes = [UndoOutside.nothingReplacedNote]
        return kept.first { UndoKeeper.keptWholly($0) == false } ?? kept.first ?? manifest
    }

    /// The project, where git can make a copy of it: of the unsaved work
    /// only, so of a large project too.
    private func usableRepository(at root: String) -> String? {
        guard let repository = UndoRepository.root(from: root),
            UndoRepository.foldersProblem(root: repository, deadline: budget.deadline) == nil
        else { return nil }
        return repository
    }

    private func record(
        _ start: UndoManifest, plan: [[String]], replaced: [[String]], notes found: [String]
    ) -> UndoManifest {
        let root = start.repoRoot
        var manifest = start
        var notes = found
        do throws(UndoSkip) {
            let copy = try store.makeCopy(id: manifest.id)
            var fingerprint = UndoFingerprint()
            var watched = budget
            watched.isSecret = { secrets.firstMatch(of: root + "/" + $0) != nil }
            watched.skipsRebuilt = true
            watched.keepsWhatFits = true
            watched.onCopy = { fingerprint.add($0, $1) }
            UndoKeeper.copyPlan(
                plan, into: &manifest, copy: copy, store: store, root: root, budget: watched, notes: &notes)
            if manifest.kind == .files {
                manifest.replaced = replaced.isEmpty ? nil : replaced.map { $0.joined(separator: "/") }
                manifest.content = fingerprint.text
            }
            manifest.notes = UndoKeeper.capped(notes)
            try store.writeManifest(manifest, in: copy)
            store.removeSame(as: manifest, deadline: budget.deadline)
        } catch {
            // With no manifest `rv undo` never finds it: nothing is kept.
            store.remove(id: manifest.id, deadline: budget.deadline)
            manifest.kind = .skipped
            manifest.notes = UndoKeeper.capped(notes + [error.note])
        }
        return manifest
    }
}
