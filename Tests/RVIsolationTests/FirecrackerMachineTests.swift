import Foundation
import Testing

@testable import RVIsolation

@Suite("Firecracker machine")
struct FirecrackerMachineTests {
    private let machine = FirecrackerMachine(
        image: .init(
            kernel: "/state/microvm/kernel/vmlinux", initFilesystem: "/state/microvm/initfs/vminit-0.54.0.ext4",
            rootFilesystem: "/run/rv/box-1/rootfs.ext4"),
        workspace: "/run/rv/box-1/workspace.ext4",
        vsockPath: "/run/rv/box-1/v.sock", relayPorts: [41_000, 41_001])

    private func json(_ machine: FirecrackerMachine) throws -> [String: Any] {
        let data = try machine.configuration().get()
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("boot source, drives, machine and vsock; no network card")
    func configuration() throws {
        let object = try json(machine)
        #expect(Set(object.keys) == ["boot-source", "drives", "machine-config", "vsock"])
        #expect(object["network-interfaces"] == nil)
        let boot = try #require(object["boot-source"] as? [String: Any])
        #expect(boot["kernel_image_path"] as? String == "/state/microvm/kernel/vmlinux")
        #expect(boot["boot_args"] as? String
            == "console=ttyS0 reboot=k panic=1 pci=off root=/dev/vda ro rootfstype=ext4 init=/sbin/vminitd")
        #expect((boot["boot_args"] as? String)?.contains("ip=") == false)
        let drives = try #require(object["drives"] as? [[String: Any]])
        #expect(drives.map { $0["drive_id"] as? String } == ["init", "rootfs", "workspace"])
        #expect(drives.map { $0["is_root_device"] as? Bool } == [true, false, false])
        #expect(drives.map { $0["is_read_only"] as? Bool } == [true, false, false])
        let vsock = try #require(object["vsock"] as? [String: Any])
        #expect(vsock["guest_cid"] as? Int == 3)
        #expect(vsock["uds_path"] as? String == "/run/rv/box-1/v.sock")
        let config = try #require(object["machine-config"] as? [String: Any])
        #expect(config["vcpu_count"] as? Int == 2)
        #expect(config["mem_size_mib"] as? Int == 2048)
    }

    @Test("the same machine always writes the same bytes")
    func deterministic() throws {
        let first = try machine.configuration().get()
        let second = try machine.configuration().get()
        #expect(first == second)
    }

    @Test("each relay arrives on its own host socket")
    func relays() {
        #expect(machine.relaySocket(forPort: 41_000) == "/run/rv/box-1/v.sock_41000")
    }

    @Test("invalid machines write nothing")
    func invalid() {
        var relative = machine
        relative.image.kernel = "vmlinux"
        #expect(relative.configuration() == .failure(.notAbsolute("vmlinux")))
        var cpus = machine
        cpus.vcpuCount = 0
        #expect(cpus.validate() == .vcpuCount(0))
        var memory = machine
        memory.memoryMiB = 64
        #expect(memory.validate() == .memory(64))
        var cid = machine
        cid.guestCID = 2
        #expect(cid.validate() == .guestCID(2))
        var port = machine
        port.relayPorts = [0]
        #expect(port.validate() == .relayPort(0))
        var long = machine
        long.vsockPath = "/" + String(repeating: "a", count: 101)
        #expect(long.validate() == .vsockPathTooLong(long.vsockPath + "_41000"))
    }

    #if os(Linux)
    @Test("the process argv has no API socket")
    func argv() {
        #expect(FirecrackerProcess.arguments(configurationPath: "/run/rv/box-1/firecracker.json", id: "box-1")
            == ["--no-api", "--config-file", "/run/rv/box-1/firecracker.json", "--id", "box-1"])
    }
    #endif
}
