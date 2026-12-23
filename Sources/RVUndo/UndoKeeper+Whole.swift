import RVDomain

/// Copies a decision hangs on: only a whole way back lets the command run.
extension UndoKeeper {
    /// Whether `manifest` holds a way back: something was kept and nothing
    /// was left out, or there was nothing unsaved to lose.
    public static func keptWholly(_ manifest: UndoManifest) -> Bool {
        // Nothing unsaved, or no file yet where a write lands: nothing to lose.
        if manifest.notes == [nothingUnsavedNote] || manifest.notes == [UndoOutside.nothingReplacedNote] {
            return true
        }
        return manifest.kind != .skipped && manifest.notes.isEmpty
    }

    /// Keeps the copies `requests` ask for, all of them whole or none at
    /// all. The command that then stops leaves nothing behind: `rv undo`
    /// offers the last command that ran, and a copy the same work had
    /// before stays.
    public static func keepWholly(_ requests: [UndoRequest], in store: UndoStore) -> Bool {
        var undecided = store
        undecided.keepsSame = true
        var kept: [UndoManifest] = []
        for request in requests {
            kept.append(keep(request, in: undecided))
            guard let last = kept.last, keptWholly(last) else {
                for manifest in store.together(with: kept) { store.remove(id: manifest.id) }
                return false
            }
        }
        for manifest in store.together(with: kept) {
            store.removeSame(as: manifest, deadline: requests.last?.deadline)
        }
        return true
    }
}
