import RVDomain
import RVPolicy
import RVService

extension ObservingState {
    /// Whether rv observes on this machine right now: what every screen
    /// asks before it says a command is stopped.
    static func current(home: HomeDirectory) -> ObservingState {
        read(home: home, pinnedByOrganization: ManagedGate.pinsEnforce(home: home))
    }
}

extension SetupEnvironment {
    /// `ObservingState.current` through this environment's own policy check.
    var observing: ObservingState {
        .read(home: home, pinnedByOrganization: managedEnforce(home))
    }
}
