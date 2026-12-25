#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVMicroVMCore

/// One process in a box's guest: made by ``BoxGuestMachine/command(_:)``,
/// not running until `start`.
package protocol BoxGuestProcess: AnyObject, Sendable {
    func start() async throws
    /// The raw exit status (``MicroVMExit/status(fromGuest:)`` bounds it).
    func wait() async throws -> Int32
    func signal(_ number: Int32) async throws
    func resize(columns: UInt16, rows: UInt16) async throws
    /// Forgets the process and frees what it held. Never throws: nothing
    /// is left to do about a failure.
    func close() async
}

/// A guest command as every wall understands it.
package struct BoxGuestCommand: Sendable {
    package enum Account: Sendable {
        /// The agent image's user, with the image's environment unless the
        /// command names its own.
        case imageUser
        case root
    }

    /// What the process is called in the guest, before a random suffix.
    package var name: String
    package var arguments: [String]
    package var account: Account = .imageUser
    /// `NAME=VALUE` entries; nil keeps the image's.
    package var environment: [String]?
    package var directory = "/"
    package var terminal = false
    package var input: AsyncStream<Data>?
    package var output: (any BoxOutputSink)?
    package var errors: (any BoxOutputSink)?

    package init(name: String, arguments: [String]) {
        self.name = name
        self.arguments = arguments
    }
}

/// A relay lane a session took, and the guest relay listening for it.
package struct BoxOpenLane: Sendable {
    package let lease: BoxLaneTargets.Lease
    package let relay: any BoxGuestProcess

    package init(lease: BoxLaneTargets.Lease, relay: any BoxGuestProcess) {
        self.lease = lease
        self.relay = relay
    }
}

/// One booted box VM, whatever runs it: Virtualization.framework on macOS,
/// Firecracker on Linux. The holder and everything it does in the guest
/// (seats, exports, turns) are written on this, once.
package protocol BoxGuestMachine: AnyObject, Sendable {
    var plan: BoxVMBootPlan { get }
    var project: String { get }
    /// The agent image's own environment, `NAME=VALUE`.
    var imageEnvironment: [String] { get }
    /// Host ports that were already in use and so are not published.
    var busyPublishPorts: [Int] { get }
    /// Box ports found at run time, asked about once each.
    var ports: BoxPortForwarder { get }

    /// Makes the process; it runs once started.
    func command(_ request: BoxGuestCommand) async throws -> any BoxGuestProcess
    /// Opens the relays of `ports` and shuts every other one; the spare
    /// lanes open or shut together.
    func setRelays(openPorts ports: Set<Int>, lanesOpen: Bool)
    /// Nil, with the lane closed, when its guest relay did not come up.
    func openLane(_ lane: Int, ports: [Int]) async -> BoxOpenLane?
    func closeLane(_ lane: BoxOpenLane) async
    /// Puts launch `token`'s staged files in the guest home. False when
    /// that did not finish.
    func stageHome(token: String, home: String?) async -> Bool
    /// The agent of launch `token` ended: its staged files go too. Until then
    /// they stay where it may read them and not change them, under
    /// `BoxHomeStage.guestDirectory`.
    func dropHome(token: String) async
    /// Nil when the guest did not answer.
    func usage() async -> BoxGuestUsage?
    func rest() async throws
    func wake() async throws
    /// Stops the VM and removes what its boot made on the host. The disks
    /// stay. Safe to call twice.
    func stop() async
}

/// Boots the VM of the first run's request. `note` gets the progress lines
/// worth showing; bytes on the VM's ports touch the activity.
package typealias BoxBoot = @Sendable (
    _ options: BoxHoldOptions, _ request: BoxAttachRequest, _ activity: BoxActivity,
    _ note: @escaping @Sendable (String) -> Void
) async throws -> any BoxGuestMachine

/// What a holder was started for: one project's VM.
package struct BoxHoldOptions: Sendable {
    package let layout: MicroVMLayout
    /// Normalized OCI reference of the agent image.
    package let image: String
    /// Canonical project path; the guest sees its private copy here.
    package let project: String
    package let id: BoxProjectID
    package let cpus: Int
    package let memoryMiB: Int
    /// Add-on toolchains attached read-only at boot (``BoxAddonMount``).
    package let addons: [BoxAddonMount]

    package init(
        layout: MicroVMLayout, image: String, project: String, id: BoxProjectID, cpus: Int, memoryMiB: Int,
        addons: [BoxAddonMount] = []
    ) {
        self.layout = layout
        self.image = image
        self.project = project
        self.id = id
        self.cpus = cpus
        self.memoryMiB = memoryMiB
        self.addons = addons
    }

    package var boxLayout: BoxProjectVMLayout { BoxProjectVMLayout(stateRoot: layout.root.path, project: id) }
}
