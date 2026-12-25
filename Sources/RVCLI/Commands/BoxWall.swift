import RVIsolation

/// How strong a box's walls are. On a Mac `rv box` takes the cage; `--linux`
/// and `--mac` take the VMs the workspace host already launches
/// (`rv workspace run --microvm` / `--macvm`). Every wall keeps the
/// project's writes on the workspace volume until it is closed.
enum BoxWall: String, Equatable, Sendable, CaseIterable {
    /// The Seatbelt cage on the workspace host. Starts at once.
    case cage
    /// A network-less Linux micro-VM booted from ``linuxImage``.
    case linux
    /// A network-less macOS VM cloned from the prepared ``macImage``.
    case mac
    /// A program of this Linux machine in rv's cage: weaker than the VM, so
    /// only ever asked for (``BoxLighter``).
    case lighter

    /// The box has a machine of its own, with its own programs and files.
    var isVM: Bool {
        switch self {
        case .linux, .mac: true
        case .cage, .lighter: false
        }
    }

    /// The image the Linux VM boots; fetched on first use.
    static var linuxImage: String { linuxImage(on: .here) }

    static func linuxImage(on host: BoxHost) -> String {
        switch host {
        case .mac: "alpine:3.20"
        case .linux: BoxAgentImage.current.reference
        }
    }

    /// The prepared image `--mac` clones (`rv box setup mac` builds it).
    static let macImage = "dev"

    /// The VM this wall launches, or nil for the cage. Default sizes.
    var microVM: MicroVMLaunchOptions? { microVM(on: .here) }

    func microVM(on host: BoxHost) -> MicroVMLaunchOptions? {
        switch self {
        case .cage, .lighter: nil
        case .linux: MicroVMLaunchOptions(image: Self.linuxImage(on: host))
        case .mac: MicroVMLaunchOptions(image: Self.macImage, guest: .macOS)
        }
    }

    /// The flag that picks this wall, or nil for a Mac's cage.
    var flag: String? {
        switch self {
        case .cage: nil
        case .linux: "--linux"
        case .mac: "--mac"
        case .lighter: BoxLighter.flag
        }
    }
}
