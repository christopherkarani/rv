public enum TypedRuleStoreError: Error, Sendable, Equatable {
    case lockFailed
    case invalidFile
    case unknownRevision
    /// F1: the machine revision log, its key, or its tip seal failed
    /// verification (forgery, reorder, truncation, or tamper). Fail closed.
    case logCorrupted
    /// F1: `policy.toml` exists but its revision log is gone. Saves,
    /// history, and rollback refuse until an explicit
    /// `reinitializeMachineLog` (`rv policy reset-log`); never re-minted silently.
    case logMissing
    /// F1: no verified log record carries the requested revision.
    case revisionNotFound
    /// A rollback bound to a preview (`PolicyRollbackBinding`) found a
    /// different head or target under the lock: the policy changed since
    /// the preview. Nothing was rolled back or sealed: on the machine layer
    /// the binding is checked before an interrupted save is reconciled, and
    /// again under the file lock (see `requireBindingBeforeReconcile`).
    case headChanged
    /// The document would render past `TypedRuleStore.maximumDocumentBytes`,
    /// which evaluation refuses to load. Nothing was written.
    case documentTooLarge
}
