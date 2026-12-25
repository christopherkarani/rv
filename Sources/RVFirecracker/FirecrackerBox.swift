import Foundation
import Glibc
import RVBoxHost
import RVMicroVMCore
import Synchronization

/// One booted box on Linux: a Firecracker VM without a network card, made
/// from the agent image and the project's own disks. The shared holder runs
/// every agent, export and turn in it through ``command(_:)``.
package final class FirecrackerBox: BoxGuestMachine {
    /// What a box is started from on this host.
    package struct Parts: Sendable {
        package var files: BoxBootFiles
        package var addons: [(mount: String, file: String)]
        /// `rv-guest-init`'s initial RAM disk.
        package var guestInit: String
        /// `rv-isolation-exec`.
        package var helper: String

        package init(files: BoxBootFiles, addons: [(mount: String, file: String)], guestInit: String, helper: String) {
            self.files = files
            self.addons = addons
            self.guestInit = guestInit
            self.helper = helper
        }
    }

    package let plan: BoxVMBootPlan
    package let project: String
    /// rv's review script on this host, there once `rv review` was on.
    let review: String
    /// The review script the guest has.
    let reviewInGuest = Mutex<Data?>(nil)
    let channel: GuestChannel
    private let ways: BoxWays
    private let process: FirecrackerProcess
    private let folders: BootFolders
    private let stopped = Atomic<Bool>(false)

    init(
        plan: BoxVMBootPlan, project: String, review: String, channel: GuestChannel, ways: BoxWays,
        process: FirecrackerProcess, folders: BootFolders
    ) {
        self.plan = plan
        self.project = project
        self.review = review
        self.channel = channel
        self.ways = ways
        self.process = process
        self.folders = folders
    }

    package var imageEnvironment: [String] { Self.imageEnvironment }

    /// What the agent image's Containerfile sets. The image arrives as a
    /// file system, which holds no environment.
    static let imageEnvironment = [
        "DEBIAN_FRONTEND=noninteractive", "LANG=C.UTF-8", "DISABLE_AUTOUPDATER=1", "HOME=/home/rv",
        "PATH=\(MicroVMGuest.defaultPath)",
    ]

    package func command(_ request: BoxGuestCommand) async throws -> any BoxGuestProcess {
        let environment: [String]
        let user: String
        switch request.account {
        case .imageUser: (user, environment) = (plan.user, imageEnvironment)
        case .root: (user, environment) = ("root", ["PATH=\(MicroVMGuest.defaultPath)"])
        }
        return try await FirecrackerGuestProcess(
            GuestRequest(
                arguments: request.arguments, environment: request.environment ?? environment,
                directory: request.directory, user: user, terminal: request.terminal),
            over: channel, input: request.input, output: request.output, errors: request.errors)
    }

    // MARK: Relays

    package var ports: BoxPortForwarder { ways.ports }
    package var busyPublishPorts: [Int] { ways.busyPublishPorts }

    package func setRelays(openPorts ports: Set<Int>, lanesOpen: Bool) {
        ways.relays.set(openPorts: ports, lanesOpen: lanesOpen)
    }

    package func openLane(_ lane: Int, ports: [Int]) async -> BoxOpenLane? {
        await ways.relays.openLane(lane, ports: ports, arguments: BoxWays.laneArguments(lane, ports: ports), in: self)
    }

    package func closeLane(_ lane: BoxOpenLane) async {
        await ways.relays.closeLane(lane, in: self)
    }

    /// The guest's end of every way. It relays for as long as the VM runs.
    func connect() async throws {
        _ = try await startRelay("rv-relay", arguments: ways.guestArguments)
        _ = try await startRelay("rv-share", arguments: BoxWays.shareArguments(user: plan.user))
    }

    // MARK: Rest

    package func rest() async throws {
        ports.rest()
        process.pause()
    }

    package func wake() async throws {
        process.resume()
        await setClock()
        ports.wake()
    }

    package func usage() async -> BoxGuestUsage? {
        guard let answer = try? await asRoot("rv-usage", GuestUsage.arguments), answer.status == 0 else { return nil }
        return GuestUsage.read(answer.output)
    }

    // MARK: The end

    /// How long the guest may take to end its programs and write its disks
    /// out. The holder waits a little longer.
    private static let endLimit: Duration = .seconds(20)

    package func stop() async {
        guard stopped.exchange(true, ordering: .acquiringAndReleasing) == false else { return }
        ways.stop()
        process.resume()
        if (try? await channel.powerOff()) != nil {
            let deadline = ContinuousClock.now + Self.endLimit
            while process.isRunning, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        process.kill()
        _ = await process.wait()
        folders.remove()
    }
}
