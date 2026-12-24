/// What Firecracker may do on the host, as `rv-isolation-exec --confine`
/// takes it (`Sources/RVIsolation/landlock_confine.c`). Pure.
///
/// Firecracker runs as the user. A guest that breaks out of its VM is then
/// that user, but for this: it reads and writes the box's own files and
/// `/dev/kvm`, reaches the relays rv opened for this VM and no other
/// socket, starts no process, and signals nobody. It is a second layer:
/// Firecracker filters its own system calls too.
package struct FirecrackerLimits: Equatable, Sendable {
    /// The lowest Landlock ABI (Linux 6.7), as the agent cage's.
    package static let floorABI = 4

    /// `rv-isolation-exec`.
    package var helper: String
    /// The pinned Firecracker.
    package var binary: String
    /// What it reads its machine from.
    package var configuration: String

    package init(helper: String, binary: String, configuration: String) {
        self.helper = helper
        self.binary = binary
        self.configuration = configuration
    }

    /// The helper's arguments. `parent` is the process that starts it and
    /// listens for the VM's connections. Every path must be free of
    /// symbolic links: the helper follows none, so a linked file is one
    /// Firecracker cannot open.
    package func arguments(for machine: FirecrackerMachine, id: String, parent: Int32) -> [String] {
        let read = [binary, configuration, machine.image.kernel, machine.image.initialRamdisk, machine.image.rootFilesystem]
            + machine.disks.addons
        let written = [machine.disks.project, machine.disks.home, machine.disks.build, machine.disks.scratch]
            + (machine.disks.signIn.map { [$0] } ?? [])
        return ["--confine", String(Self.floorABI)]
            + read.flatMap { ["--read", $0] }
            + written.flatMap { ["--write", $0] }
            + ["--device", "/dev/kvm", "--vsock", machine.vsockPath, "--parent", String(parent)]
            + ["--", binary, "firecracker", "--no-api", "--config-file", configuration, "--id", id]
    }
}
