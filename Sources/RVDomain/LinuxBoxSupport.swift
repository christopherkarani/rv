/// The parts of `rv box` that Linux gets one at a time.
public enum LinuxBoxFeature: String, CaseIterable, Sendable {
    case workspaceRun
    case box
    case agents
    case landing
    case term
    case devServers
    case cageFallback
}

/// Whether a part of `rv box` works on Linux yet. Every place that refuses
/// one there asks this, so a part opens everywhere at once.
public enum LinuxBoxSupport {
    /// Proved, and open to everyone.
    static let opened: Set<LinuxBoxFeature> = []

    /// Also true for every part in a debug build made with `RV_LINUX_BOX=1`
    /// (`Package.swift`). Nothing at run time can open one.
    public static func isOpen(_ feature: LinuxBoxFeature) -> Bool {
        #if RV_LINUX_BOX
        true
        #else
        opened.contains(feature)
        #endif
    }
}
