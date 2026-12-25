import Testing

#if os(macOS)
private let isMac = true
#else
private let isMac = false
#endif

extension Trait where Self == ConditionTrait {
    /// The test runs a command in the Mac's process sandbox. A workspace on
    /// Linux runs its commands in a VM, and in nothing less.
    static var runsInSeatbelt: Self { .enabled(if: isMac, "Seatbelt is part of macOS") }

    /// The test leaves a workspace behind and opens it again. On Linux rv
    /// refuses the second time: it can't recover its copy yet.
    static var recoversAWorkspace: Self { .enabled(if: isMac, "rv recovers no Linux workspace yet") }
}
