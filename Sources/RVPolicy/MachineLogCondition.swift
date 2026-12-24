/// What the machine revision log's files say (`TypedRuleStore.machineLogCondition`).
public enum MachineLogCondition: Equatable, Sendable {
    /// Verified end to end, or a fresh config directory with no history yet.
    case intact
    /// One save was cut short. The next save completes it, history kept.
    case interruptedSave
    /// `policy.toml` exists, but its log (or the list `rv policy list`
    /// reads) is gone.
    case missing
    /// The log, its key, its seal or its list failed verification.
    case damaged

    /// Only a log no save can continue is started over: a reset drops
    /// every earlier revision.
    public var needsReset: Bool {
        switch self {
        case .missing, .damaged: true
        case .intact, .interruptedSave: false
        }
    }
}
