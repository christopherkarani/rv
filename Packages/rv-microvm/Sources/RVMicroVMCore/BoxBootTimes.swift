/// Where one box start's time went, for the holder's log: the VM itself,
/// bringing the project folder up to date in it (rv-box-init), and what was
/// left to wait for on the box's own site answers. Milliseconds only.
public struct BoxBootTimes: Sendable, Equatable {
    public let machine: Duration
    public let folder: Duration
    public let sites: Duration

    public init(machine: Duration, folder: Duration, sites: Duration) {
        self.machine = machine
        self.folder = folder
        self.sites = sites
    }

    public var line: String {
        "boot: vm \(Self.ms(machine)) ms, folder \(Self.ms(folder)) ms, sites \(Self.ms(sites)) ms\n"
    }

    private static func ms(_ duration: Duration) -> Int64 {
        duration.components.seconds * 1_000 + duration.components.attoseconds / 1_000_000_000_000_000
    }
}
