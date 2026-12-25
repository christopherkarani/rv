#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVMicroVMCore

/// The host's side of one box's ports: a unix socket per way in, in the
/// VM's own folder, with rv's checks behind it. How a guest's connection
/// gets to a socket is the runtime's: Containerization relays unix sockets,
/// Firecracker has vsock.
package final class BoxRelays: Sendable {
    /// rv's services and the host ports the owner granted.
    package let plan: RelayPlan
    /// gh's way to the gateway, when the box has one.
    package let githubSocket: String?
    /// Where ``PublishRelay`` finds each published port's way into the guest.
    package let published: [(port: Int, hostSocket: String)]
    /// Where ``BoxPortForwarder`` reaches the guest relay.
    package let forwardSocket: String
    private let boot: HostRelay
    /// Spare relay lanes for joining runs (``BoxSeatLanes``).
    private let lanes: BoxLaneRelay
    private let github: GitHubAPIRelay?

    private init(
        plan: RelayPlan, published: [(port: Int, hostSocket: String)], forwardSocket: String, githubSocket: String?,
        boot: HostRelay, lanes: BoxLaneRelay, github: GitHubAPIRelay?
    ) {
        self.plan = plan
        self.published = published
        self.forwardSocket = forwardSocket
        self.githubSocket = githubSocket
        self.boot = boot
        self.lanes = lanes
        self.github = github
    }

    /// Listens on every socket the guest will connect to, all or none.
    /// `gatewayPort` counts only when it is one of `relayPorts`.
    package static func start(
        directory: String, relayPorts: [Int], publishPorts: [Int], gatewayPort: Int?, activity: BoxActivity?
    ) throws(SetupError) -> BoxRelays {
        func path(_ name: String) throws(SetupError) -> String {
            let path = "\(directory)/\(name)"
            guard path.utf8.count <= RelayPlan.maxSocketPathBytes else {
                throw SetupError("relay socket path is too long: \(path)")
            }
            return path
        }
        let plan: RelayPlan
        switch RelayPlan.make(ports: relayPorts, hostDirectory: directory) {
        case .failure(let error): throw SetupError(error.description)
        case .success(let made): plan = made
        }
        var published: [(port: Int, hostSocket: String)] = []
        for port in publishPorts { published.append((port, try path("q\(port).sock"))) }
        let forwardSocket = try path(BoxPortForwardWire.hostSocketName)
        let gateway = gatewayPort.flatMap { relayPorts.contains($0) ? $0 : nil }
        let githubSocket = gateway == nil ? nil : try path(BoxGitHubRelay.hostSocketName)

        let boot = try started(HostRelay.start(plan, activity: activity))
        do throws(SetupError) {
            let lanes = try started(BoxLaneRelay.start(relayDirectory: directory, activity: activity))
            do throws(SetupError) {
                var github: GitHubAPIRelay?
                if let gateway, let githubSocket {
                    github = try started(GitHubAPIRelay.start(hostSocket: githubSocket, gatewayPort: gateway))
                }
                return BoxRelays(
                    plan: plan, published: published, forwardSocket: forwardSocket, githubSocket: githubSocket,
                    boot: boot, lanes: lanes, github: github)
            } catch {
                lanes.stop()
                throw error
            }
        } catch {
            boot.stop()
            throw error
        }
    }

    private static func started<Relay>(_ result: Result<Relay, RelayError>) throws(SetupError) -> Relay {
        switch result {
        case .success(let relay): return relay
        case .failure(let error): throw SetupError(error.description)
        }
    }

    package func stop() {
        boot.stop()
        lanes.stop()
        github?.stop()
    }

    /// Opens the relays to rv's ports that a live session relays (`ports`:
    /// the proxy, gateway and MCP bridge relays, and gh's socket, which
    /// leads to the gateway) and shuts the rest; the lanes open or shut
    /// together.
    package func set(openPorts ports: Set<Int>, lanesOpen: Bool) {
        boot.setOpen(ports: ports)
        lanes.setOpen(lanesOpen)
        if let github { github.setOpen(ports.contains(github.gatewayPort)) }
    }

    /// Opens lane `lane` for a joining session: its host side leads to
    /// `ports`, and a guest relay of `machine`'s (`arguments`) listens on
    /// guest loopback on the same ports, which the port forwarder then
    /// never offers. Nil, with the lane closed, when the guest relay did not
    /// come up.
    package func openLane(
        _ lane: Int, ports: [Int], arguments: [String]?, in machine: any BoxGuestMachine
    ) async -> (any BoxGuestProcess)? {
        guard let arguments else { return nil }
        machine.ports.reserveLane(ports)
        lanes.open(lane: lane, ports: ports)
        do {
            return try await machine.startRelay("rv-lane-\(lane)", arguments: arguments)
        } catch {
            report("\(error)")
            // Its ports may be offered again.
            machine.ports.releaseLane(lanes.close(lane: lane))
            return nil
        }
    }

    /// Closes lane `lane` and ends its guest relay. Its ports may be
    /// offered again only once that relay stopped listening on them.
    package func closeLane(_ lane: Int, relay: (any BoxGuestProcess)?, in machine: any BoxGuestMachine) async {
        let freed = lanes.close(lane: lane)
        if let relay {
            try? await relay.signal(SIGKILL)
            _ = try? await relay.wait()
            await relay.close()
        }
        machine.ports.releaseLane(freed)
    }
}

extension BoxGuestMachine {
    /// Runs the guest relay (`arguments`) as root, like the one every box
    /// boots with, until it listens; it then relays until it is closed.
    package func startRelay(_ name: String, arguments: [String]) async throws -> any BoxGuestProcess {
        var command = BoxGuestCommand(name: name, arguments: arguments)
        command.account = .root
        command.environment = ["PATH=\(MicroVMGuest.defaultPath)"]
        let ready = ReadyLatch()
        let errors = CapturedOutput()
        command.output = ready
        command.errors = errors
        let relay = try await self.command(command)
        do {
            try await relay.start()
        } catch {
            await relay.close()
            throw error
        }
        guard await ready.waitWithinLimit() else {
            try? await relay.signal(SIGKILL)
            await relay.close()
            throw BoxRelays.notReady(errors)
        }
        return relay
    }
}

extension BoxRelays {
    /// The guest relay whose stderr is `errors` never listened.
    package static func notReady(_ errors: CapturedOutput) -> SetupError {
        let detail = BoxGuestInitOutput.printable(
            errors.text.trimmingCharacters(in: .whitespacesAndNewlines), keepingNewlines: true)
        return SetupError("guest relay did not start\(detail.isEmpty ? "" : ": \(detail)")")
    }
}
