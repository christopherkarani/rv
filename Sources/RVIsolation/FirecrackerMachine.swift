import Foundation

/// The Firecracker micro-VM: the Linux box where `/dev/kvm` works (plan
/// piece 8.2). Same agent image as the Mac micro-VM, same relays, no
/// network card. Pure: `configuration()` is the JSON Firecracker reads
/// with `--no-api --config-file`; `FirecrackerProcess` (Linux only)
/// starts it.
///
/// The image is the one `Packages/rv-microvm` prepares (`MicroVMLayout`:
/// `kernel/vmlinux`, the `initfs/vminit-*.ext4` init filesystem and the
/// per-image `rootfs/<digest>.ext4`), built for the host's architecture:
/// Firecracker boots an uncompressed x86-64 or arm64 `vmlinux`. That
/// package owns the recipe; this only names the files it is given.
///
/// What leaves the VM: nothing but vsock. There is no `network-interfaces`
/// entry at all, so the guest has no network device. Each relay is a
/// guest connection to the host (CID 2) on a port, which Firecracker
/// hands to the Unix socket `<vsock path>_<port>` on the host; rv listens
/// there and bridges to the service on host loopback (the proxy, the
/// gateway), exactly the ports the Mac micro-VM relays.
public struct FirecrackerMachine: Equatable, Sendable {
    public struct Image: Equatable, Sendable {
        /// Uncompressed `vmlinux`.
        public var kernel: String
        /// The init filesystem (vminitd), the root device, read-only.
        public var initFilesystem: String
        /// This box's copy of the agent image's root filesystem, writable.
        public var rootFilesystem: String

        public init(kernel: String, initFilesystem: String, rootFilesystem: String) {
            self.kernel = kernel
            self.initFilesystem = initFilesystem
            self.rootFilesystem = rootFilesystem
        }
    }

    public enum Invalid: Error, Equatable, Sendable {
        case notAbsolute(String)
        case vcpuCount(Int)
        case memory(Int)
        /// CIDs 0 to 2 are the hypervisor, local and the host.
        case guestCID(UInt32)
        /// `<vsock path>_<port>` must fit a Unix socket address (107 bytes).
        case vsockPathTooLong(String)
        case relayPort(Int)
    }

    /// The vsock CID that means "the host" to a guest.
    public static let hostCID: UInt32 = 2
    /// Longest path a Unix socket address holds (`sun_path` less its NUL).
    public static let maximumSocketPath = 107
    /// The init vminitd runs as; its gRPC is reached over vsock.
    public static let defaultInit = "/sbin/vminitd"

    public var image: Image
    /// The project's private copy as an ext4 image, writable, when the
    /// box carries one (no virtio-fs in Firecracker: review reads it back).
    public var workspace: String?
    public var vcpuCount: Int
    public var memoryMiB: Int
    public var guestCID: UInt32
    /// The host side of the guest's vsock device.
    public var vsockPath: String
    /// Host loopback ports the guest may reach, each through its own
    /// `<vsock path>_<port>` socket.
    public var relayPorts: [Int]
    public var initPath: String

    public init(
        image: Image,
        workspace: String? = nil,
        vcpuCount: Int = 2,
        memoryMiB: Int = 2048,
        guestCID: UInt32 = 3,
        vsockPath: String,
        relayPorts: [Int] = [],
        initPath: String = FirecrackerMachine.defaultInit
    ) {
        self.image = image
        self.workspace = workspace
        self.vcpuCount = vcpuCount
        self.memoryMiB = memoryMiB
        self.guestCID = guestCID
        self.vsockPath = vsockPath
        self.relayPorts = relayPorts
        self.initPath = initPath
    }

    /// The kernel command line: serial console, no PCI scan, the init
    /// filesystem as a read-only root, vminitd as init. No `ip=`: there
    /// is no network to configure.
    public var bootArguments: String {
        "console=ttyS0 reboot=k panic=1 pci=off root=/dev/vda ro rootfstype=ext4 init=\(initPath)"
    }

    /// The host Unix socket a guest connection to the host's `port`
    /// arrives on.
    public func relaySocket(forPort port: Int) -> String {
        "\(vsockPath)_\(port)"
    }

    public func validate() -> Invalid? {
        let paths = [image.kernel, image.initFilesystem, image.rootFilesystem, vsockPath] + (workspace.map { [$0] } ?? [])
        if let path = paths.first(where: { $0.hasPrefix("/") == false }) { return .notAbsolute(path) }
        guard (1...32).contains(vcpuCount) else { return .vcpuCount(vcpuCount) }
        guard memoryMiB >= 128 else { return .memory(memoryMiB) }
        guard guestCID > Self.hostCID else { return .guestCID(guestCID) }
        if let port = relayPorts.first(where: { (1...65535).contains($0) == false }) { return .relayPort(port) }
        let longest = relayPorts.map(relaySocket(forPort:)).max(by: { $0.utf8.count < $1.utf8.count }) ?? vsockPath
        guard longest.utf8.count <= Self.maximumSocketPath else { return .vsockPathTooLong(longest) }
        return nil
    }

    /// Firecracker's `--config-file` JSON, keys sorted.
    public func configuration() -> Result<Data, Invalid> {
        if let invalid = validate() { return .failure(invalid) }
        var drives = [
            Configuration.Drive(id: "init", path: image.initFilesystem, isRoot: true, readOnly: true),
            Configuration.Drive(id: "rootfs", path: image.rootFilesystem, isRoot: false, readOnly: false),
        ]
        if let workspace {
            drives.append(Configuration.Drive(id: "workspace", path: workspace, isRoot: false, readOnly: false))
        }
        let configuration = Configuration(
            bootSource: .init(kernel: image.kernel, bootArguments: bootArguments),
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
            var bootArguments: String
            enum CodingKeys: String, CodingKey {
                case kernel = "kernel_image_path"
                case bootArguments = "boot_args"
            }
        }

        struct Drive: Encodable {
            var id: String
            var path: String
            var isRoot: Bool
            var readOnly: Bool
            enum CodingKeys: String, CodingKey {
                case id = "drive_id"
                case path = "path_on_host"
                case isRoot = "is_root_device"
                case readOnly = "is_read_only"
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
