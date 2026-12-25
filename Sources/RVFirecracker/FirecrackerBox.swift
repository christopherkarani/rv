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
    package let busyPublishPorts: [Int] = []
    package let ports: BoxPortForwarder
    let channel: GuestChannel
    private let process: FirecrackerProcess
    private let folders: BootFolders
    private let stopped = Atomic<Bool>(false)

    init(
        plan: BoxVMBootPlan, project: String, ports: BoxPortForwarder, channel: GuestChannel,
        process: FirecrackerProcess, folders: BootFolders
    ) {
        self.plan = plan
        self.project = project
        self.ports = ports
        self.channel = channel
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

    // Step B6 of the Linux port relays rv's services into the box here;
    // until then ``boot(_:_:parts:activity:note:)`` refuses a run with any.

    package func setRelays(openPorts ports: Set<Int>, lanesOpen: Bool) {}
    package func openLane(_ lane: Int, ports: [Int]) async -> (any BoxGuestProcess)? { nil }
    package func closeLane(_ lane: Int, relay: (any BoxGuestProcess)?) async {}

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
        ports.stop()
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
