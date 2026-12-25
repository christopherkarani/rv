/// Which Mac ports the spare relay lanes (``BoxSeatLanes``) lead to.
///
/// A lane number is handed out again as soon as its session ends, also
/// while that session's lane is still opening. So closing takes the
/// ``Lease`` its opening gave: a lane another session has since opened
/// stays open.
public struct BoxLaneTargets: Sendable {
    public struct Lease: Equatable, Sendable {
        public let lane: Int
        public let ports: [Int]
        fileprivate let number: Int
    }

    private var leases: [Int: Lease] = [:]
    private var opened = 0

    public init() {}

    /// Points `lane`'s slots at `ports`, in order; the rest lead nowhere.
    public mutating func open(lane: Int, ports: [Int]) -> Lease {
        opened += 1
        let lease = Lease(lane: lane, ports: ports, number: opened)
        leases[lane] = lease
        return lease
    }

    /// The Mac port a slot leads to now, if any.
    public func port(lane: Int, slot: Int) -> Int? {
        guard let ports = leases[lane]?.ports, ports.indices.contains(slot) else { return nil }
        return ports[slot]
    }

    /// The lane leads nowhere again, unless another session opened it
    /// since. Returns the lease's ports no open lane leads to.
    public mutating func close(_ lease: Lease) -> [Int] {
        if leases[lease.lane] == lease { leases[lease.lane] = nil }
        return lease.ports.filter { port in !leases.values.contains { $0.ports.contains(port) } }
    }

    public mutating func closeAll() { leases = [:] }
}
