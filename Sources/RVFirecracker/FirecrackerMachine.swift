import Foundation

/// The Firecracker micro-VM: the Linux box where `/dev/kvm` works (plan
/// piece 8.2). Same agent image as the Mac micro-VM, same relays, no
/// network card. Pure: `configuration()` is the JSON Firecracker reads
/// with `--no-api --config-file`; `FirecrackerProcess` (Linux only)
/// starts it.
///
/// The VM boots the agent image itself: an initramfs holding only
/// `rv-guest-init` (`Scripts/build-guest-init.sh`) puts a throwaway scratch
/// disk over it as the root filesystem, then runs what the host asks for
/// over vsock. vminitd, the Mac micro-VM's init, is published for arm64
/// only.
///
/// Firecracker has no shared folders, so the project's copy, the home
/// folder and the build folders are disks (`BoxGuestDevices.firecracker`).
///
/// What leaves the VM: nothing but vsock. There is no `network-interfaces`
/// entry at all, so the guest has no network device. Each relay is a
/// guest connection to the host (CID 2) on a port, which Firecracker
/// hands to the Unix socket `<vsock path>_<port>` on the host; rv listens
/// there and bridges to the service on host loopback (the proxy, the
/// gateway), exactly the ports the Mac micro-VM relays.
package struct FirecrackerMachine: Equatable, Sendable {
    package struct Image: Equatable, Sendable {
        /// For the host's architecture: an uncompressed ELF `vmlinux` on
        /// x86-64, a PE `Image` on arm64.
        package var kernel: String
        /// The uncompressed cpio archive whose `/init` is `rv-guest-init`.
        package var initialRamdisk: String
        /// The agent image as one EROFS file, attached read-only: every
        /// box on the machine shares it.
        package var rootFilesystem: String

        package init(kernel: String, initialRamdisk: String, rootFilesystem: String) {
            self.kernel = kernel
            self.initialRamdisk = initialRamdisk
            self.rootFilesystem = rootFilesystem
        }
    }

    /// The disks after the root, in attach order. The guest finds each by
    /// its device name (`vdb` on), which that order alone decides.
    package struct Disks: Equatable, Sendable {
        /// Writable, kept between boots.
        package var project: String
        package var home: String
        package var build: String
        /// Writable, blank at every boot: `rv-guest-init` formats it and
        /// keeps the box's changes to the image there.
        package var scratch: String
        /// Writable, kept between boots: the agent's sign-in.
        package var signIn: String?
        /// Read-only EROFS files, such as the Swift toolchain.
        package var addons: [String]

        package init(
            project: String, home: String, build: String, scratch: String, signIn: String? = nil, addons: [String] = []
        ) {
            self.project = project
            self.home = home
            self.build = build
            self.scratch = scratch
            self.signIn = signIn
            self.addons = addons
        }

        var paths: [String] {
            [project, home, build, scratch] + (signIn.map { [$0] } ?? []) + addons
        }
    }

    package enum Invalid: Error, Equatable, Sendable {
        case notAbsolute(String)
        case vcpuCount(Int)
        case memory(Int)
        /// CIDs 0 to 2 are the hypervisor, local and the host.
        case guestCID(UInt32)
        /// `<vsock path>_<port>` must fit a Unix socket address (107 bytes).
        case vsockPathTooLong(String)
        case relayPort(Int)
        /// Without the sign-in disk an add-on would take its device name.
        case addonWithoutSignIn
    }

    /// The vsock CID that means "the host" to a guest.
    package static let hostCID: UInt32 = 2
    /// Longest path a Unix socket address holds (`sun_path` less its NUL).
    package static let maximumSocketPath = 107
    /// Serial console with warnings only, no PCI scan, a reset ends the
    /// VM. No `ip=`: there is no network to configure.
    package static let bootArguments = "console=ttyS0 reboot=k panic=1 pci=off loglevel=4 8250.nr_uarts=1"

    package var image: Image
    package var disks: Disks
    package var vcpuCount: Int = 2
    package var memoryMiB: Int = 2048
    package var guestCID: UInt32 = 3
    /// The host side of the guest's vsock device.
    package var vsockPath: String
    /// Host loopback ports the guest may reach, each through its own
    /// `<vsock path>_<port>` socket.
    package var relayPorts: [Int] = []

    /// The host Unix socket a guest connection to the host's `port`
    /// arrives on.
    package func relaySocket(forPort port: Int) -> String {
        "\(vsockPath)_\(port)"
    }

    package func validate() -> Invalid? {
        let paths = [image.kernel, image.initialRamdisk, image.rootFilesystem, vsockPath] + disks.paths
        if let path = paths.first(where: { $0.hasPrefix("/") == false }) { return .notAbsolute(path) }
        guard (1...32).contains(vcpuCount) else { return .vcpuCount(vcpuCount) }
        guard memoryMiB >= 128 else { return .memory(memoryMiB) }
        guard guestCID > Self.hostCID else { return .guestCID(guestCID) }
        guard disks.addons.isEmpty || disks.signIn != nil else { return .addonWithoutSignIn }
        if let port = relayPorts.first(where: { (1...65535).contains($0) == false }) { return .relayPort(port) }
        let longest = relayPorts.map(relaySocket(forPort:)).max(by: { $0.utf8.count < $1.utf8.count }) ?? vsockPath
        guard longest.utf8.count <= Self.maximumSocketPath else { return .vsockPathTooLong(longest) }
        return nil
    }

    /// Firecracker's `--config-file` JSON, keys sorted.
    package func configuration() -> Result<Data, Invalid> {
        if let invalid = validate() { return .failure(invalid) }
        // The order is the guest's device names: vda, then vdb on.
        var drives = [
            Configuration.Drive(id: "rootfs", path: image.rootFilesystem, isRoot: true, readOnly: true),
            Configuration.Drive(id: "project", path: disks.project, cache: "Writeback"),
            Configuration.Drive(id: "home", path: disks.home, cache: "Writeback"),
            Configuration.Drive(id: "build", path: disks.build, cache: "Writeback"),
            Configuration.Drive(id: "scratch", path: disks.scratch),
        ]
        if let signIn = disks.signIn {
            drives.append(Configuration.Drive(id: "signin", path: signIn, cache: "Writeback"))
        }
        for (index, addon) in disks.addons.enumerated() {
            drives.append(Configuration.Drive(id: "addon\(index)", path: addon, readOnly: true))
        }
        let configuration = Configuration(
            bootSource: .init(
                kernel: image.kernel, initialRamdisk: image.initialRamdisk, bootArguments: Self.bootArguments),
            drives: drives,
            machine: .init(vcpuCount: vcpuCount, memoryMiB: memoryMiB),
            vsock: .init(guestCID: guestCID, path: vsockPath)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Plain strings, numbers and booleans: encoding cannot fail.
        return .success((try? encoder.encode(configuration)) ?? Data())
    }

    /// The file's shape. No `network-interfaces` member exists to fill.
    struct Configuration: Encodable {
        struct BootSource: Encodable {
            var kernel: String
            var initialRamdisk: String
            var bootArguments: String
            enum CodingKeys: String, CodingKey {
                case kernel = "kernel_image_path"
                case initialRamdisk = "initrd_path"
                case bootArguments = "boot_args"
            }
        }

        struct Drive: Encodable {
            var id: String
            var path: String
            var isRoot = false
            var readOnly = false
            /// `Writeback` where a disk outlives its VM: the guest's own
            /// flushes then reach the host's disk, so a power cut leaves
            /// what an ordinary computer's would.
            var cache: String?
            enum CodingKeys: String, CodingKey {
                case id = "drive_id"
                case path = "path_on_host"
                case isRoot = "is_root_device"
                case readOnly = "is_read_only"
                case cache = "cache_type"
            }
        }

        struct Machine: Encodable {
            var vcpuCount: Int
            var memoryMiB: Int
            var smt = false
            enum CodingKeys: String, CodingKey {
                case vcpuCount = "vcpu_count"
                case memoryMiB = "mem_size_mib"
                case smt
            }
        }

        struct Vsock: Encodable {
            var guestCID: UInt32
            var path: String
            enum CodingKeys: String, CodingKey {
                case guestCID = "guest_cid"
                case path = "uds_path"
            }
        }

        var bootSource: BootSource
        var drives: [Drive]
        var machine: Machine
        var vsock: Vsock

        enum CodingKeys: String, CodingKey {
            case bootSource = "boot-source"
            case drives
            case machine = "machine-config"
            case vsock
        }
    }
}
