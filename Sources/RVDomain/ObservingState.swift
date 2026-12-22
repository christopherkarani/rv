/// Whether rv is observing, and for whom: the one answer every screen
/// takes, so none says rv stops what it only logs.
///
/// config.json holds three switches: `rv observe on` (`guard.observe`,
/// every call runs), the stored machine mode (`guard.mode`) and one mode
/// per agent (`guard.hosts`). `rv pause` is apart: it ends on its own and
/// each screen names when. An organization policy that pins enforce turns
/// all three off.
public struct ObservingState: Sendable, Equatable {
    /// `rv observe on` is in force: every agent's command runs.
    public var everything: Bool
    /// The machine-wide mode is observe.
    public var machine: Bool
    /// The agents set to observe on their own, in name order.
    public var hosts: [HookHost]

    public static let off = ObservingState(everything: false, machine: false, hosts: [])

    public init(everything: Bool, machine: Bool, hosts: [HookHost]) {
        self.everything = everything
        self.machine = machine
        self.hosts = hosts
    }

    /// From a decoded config. `everything` is the caller's: the config text
    /// alone can't say it is in force (`ObserveAllSwitch` checks the file).
    public init(config: GuardConfig, everything: Bool) {
        self.init(
            everything: everything,
            machine: config.machineMode == .observe,
            hosts: config.hosts.filter { $0.value == .observe }.keys.sorted { $0.rawValue < $1.rawValue })
    }

    /// Observing for every agent, not only for some.
    public var isMachineWide: Bool { everything || machine }

    /// Observing for at least one agent.
    public var isOn: Bool { isMachineWide || hosts.isEmpty == false }
}
