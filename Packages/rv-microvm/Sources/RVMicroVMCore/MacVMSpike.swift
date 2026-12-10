// SPIKE ONLY (Mac box spikes S1 to S4, Scripts/spikes/macbox). Never merge.

/// What the spike host and the spike guest agent agree on.
public enum MacVMSpike {
    /// A `sandboxProfile` with this value runs the command without `sandbox-exec`.
    public static let noSandboxProfile = "(spike-no-sandbox)"
    /// Sessions no longer kill every process of the guest user when they end.
    public static let keepsUserProcesses = true
    /// The agent in the logged-in user's session listens here.
    public static let guiAgentPort: UInt32 = 1025
    public static let guiAgentVerb = "gui-agent"
    public static let guiAgentLabel = "dev.rv.macvm-gui-agent"
}
