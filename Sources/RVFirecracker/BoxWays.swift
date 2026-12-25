import RVBoxHost
import RVMicroVMCore

/// Every way between one box and this host, all of them vsock connections.
/// The host's ends are up before the VM starts, and the guest's
/// (``guestArguments``) before an agent runs.
struct BoxWays: Sendable {
    /// The vsock ports of the relays. rv's services keep the numbers their
    /// addresses have; the others come after the last TCP port. All differ,
    /// though the guest's own and the host's could not clash: the guest
    /// relay takes no number twice.
    enum Port {
        // The guest connects to these, and rv listens.
        static let github: UInt32 = 0x1_0001
        static let claudeLogin: UInt32 = 0x1_0002
        static func service(_ port: Int) -> UInt32 { UInt32(truncatingIfNeeded: port) }
        static func lane(_ lane: Int, slot: Int) -> UInt32 {
            0x1_0100 + UInt32(truncatingIfNeeded: lane * BoxSeatLanes.portsPerLane + slot)
        }

        // The guest listens on these, and rv connects.
        static let forward: UInt32 = 0x1_0000
        static func published(_ port: Int) -> UInt32 { 0x2_0000 + UInt32(truncatingIfNeeded: port) }
    }

    let relays: BoxRelays
    /// Published ports another program of this host has.
    let busyPublishPorts: [Int]
    let ports: BoxPortForwarder
    private let doors: VsockDoors
    private let publish: PublishRelay

    /// `sockets`: the boot's folder for unix sockets.
    static func open(
        _ channel: GuestChannel, sockets: String, plan: BoxVMBootPlan, gatewayPort: Int?, project: String,
        layout: BoxProjectVMLayout, activity: BoxActivity?
    ) throws(SetupError) -> BoxWays {
        let relays = try BoxRelays.start(
            directory: sockets, relayPorts: plan.relayPorts, publishPorts: plan.publishPorts, gatewayPort: gatewayPort,
            activity: activity)
        var into = relays.plan.entries.map { VsockDoors.Door(port: Port.service($0.port), socket: $0.hostSocket) }
        into += BoxLaneRelay.sockets(relayDirectory: sockets).map {
            VsockDoors.Door(port: Port.lane($0.slot.lane, slot: $0.slot.slot), socket: $0.host)
        }
        if let socket = relays.githubSocket { into.append(VsockDoors.Door(port: Port.github, socket: socket)) }
        var outOf = relays.published.map { VsockDoors.Door(port: Port.published($0.port), socket: $0.hostSocket) }
        outOf.append(VsockDoors.Door(port: Port.forward, socket: relays.forwardSocket))
        let login = FolderShare(path: plan.claudeLoginShare)
        let doors: VsockDoors
        do throws(SetupError) {
            doors = try VsockDoors.open(channel, into: into, outOf: outOf, services: [
                VsockDoors.Service(port: Port.claudeLogin) { login.serve($0) }
            ])
        } catch {
            relays.stop()
            throw error
        }
        let (publish, busy) = PublishRelay.start(relays.published, activity: activity)
        let ports = BoxPortForwarder.start(
            hostSocket: relays.forwardSocket, project: project, layout: layout,
            reserved: Set(plan.relayPorts + plan.publishPorts), activity: activity, asksAtTerminal: true)
        return BoxWays(relays: relays, busyPublishPorts: busy, ports: ports, doors: doors, publish: publish)
    }

    /// The guest relay every box runs, with its ends of these ways.
    var guestArguments: [String] {
        var arguments = [MicroVMGuest.relayPath]
        arguments += relays.plan.entries.map { "\($0.port)=\(Self.end(Port.service($0.port)))" }
        arguments += relays.published.map { "pub:\($0.port)=\(Self.end(Port.published($0.port)))" }
        arguments.append("fwd=\(Self.end(Port.forward))")
        if relays.githubSocket != nil {
            arguments.append("sock:\(BoxGitHubRelay.guestSocket)=\(Self.end(Port.github))")
        }
        return arguments
    }

    /// The guest relay of one joining session (``BoxSeatLanes``).
    static func laneArguments(_ lane: Int, ports: [Int]) -> [String]? {
        BoxSeatLanes.relayArguments(relayPath: MicroVMGuest.relayPath, lane: lane, ports: ports) { slot in
            end(Port.lane(lane, slot: slot))
        }
    }

    /// The guest's half of ``FolderShare``: mounts the folder with Claude's
    /// login for the image's user, one folder for every box on this host.
    static func shareArguments(user: String) -> [String] {
        [MicroVMGuest.relayPath, "--share", user, BoxClaudeLogin.guestDirectory, end(Port.claudeLogin)]
    }

    private static func end(_ port: UInt32) -> String { "vsock:\(port)" }

    func stop() {
        publish.stop()
        ports.stop()
        doors.stop()
        relays.stop()
    }
}
