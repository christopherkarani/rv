import Foundation
import Testing

@testable import RVIsolation

@Suite("Firecracker machine")
struct FirecrackerMachineTests {
    private let machine = FirecrackerMachine(
        image: .init(
            kernel: "/state/microvm/kernel/vmlinux", initialRamdisk: "/state/microvm/guest-init.cpio",
            rootFilesystem: "/state/microvm/images/agent.erofs"),
        disks: .init(
            project: "/run/rv/box-1/project.ext4", home: "/run/rv/box-1/home.ext4", build: "/run/rv/box-1/build.ext4",
            scratch: "/run/rv/box-1/scratch.ext4", signIn: "/run/rv/box-1/login.ext4",
            addons: ["/state/microvm/images/swift.erofs"]),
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
        #expect(boot["initrd_path"] as? String == "/state/microvm/guest-init.cpio")
        #expect(boot["boot_args"] as? String 
            == "console=ttyS0 reboot=k panic=1 pci=off loglevel=4 8250.nr_uarts=1")
        #expect((boot["boot_args"] as? String)?.contains("ip=") == false)
        let drives = try #require(object["drives"] as? [[String: Any]])
        #expect(drives.map { $0["drive_id"] as? String } 
            == ["rootfs", "project", "home", "build", "scratch", "signin", "addon0"])
        #expect(drives.map { $0["is_root_device"] as? Bool } == [true, false, false, false, false, false, false])
        #expect(drives.map { $0["is_read_only"] as? Bool } == [true, false, false, false, false, false, true])
        let vsock = try #require(object["vsock"] as? [String: Any])
        #expect(vsock["guest_cid"] as? Int == 3)
        #expect(vsock["uds_path"] as? String == "/run/rv/box-1/v.sock")
        let config = try #require(object["machine-config"] as? [String: Any])
        #expect(config["vcpu_count"] as? Int == 2)
        #expect(config["mem_size_mib"] as? Int == 2048)
    }

    @Test("each disk gets the device name the guest plan mounts")
    func deviceNames() throws {
        let drives = try #require(try json(machine)["drives"] as? [[String: Any]])
        let named = Dictionary(
            uniqueKeysWithValues: zip(
                drives.compactMap { $0["drive_id"] as? String }, "abcdefg".map { "/dev/vd\($0)" }))
        #expect(named["project"] == BoxGuestDevices.firecracker.project)
        #expect(named["home"] == BoxGuestDevices.firecracker.home)
        #expect(named["build"] == BoxGuestDevices.firecracker.build)
        // rv-guest-init formats this one, so nothing else may land on it.
        #expect(named["scratch"] == "/dev/vde")
    }

    /// `Scripts/firecracker-e2e.sh` boots this file under real Firecracker,
    /// so what it proves holds for what this type writes.
    @Test("the boot proof uses the configuration this type writes")
    func bootProofConfiguration() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let proof = try Data(contentsOf: repository.appendingPathComponent("Scripts/firecracker-e2e/machine.json"))
        let run = "/RUN"
        let booted = FirecrackerMachine(
            image: .init(
                kernel: run + "/vmlinux", initialRamdisk: run + "/init.cpio", rootFilesystem: run + "/rootfs.erofs"),
            disks: .init(
                project: run + "/project.ext4", home: run + "/home.ext4", build: run + "/build.ext4",
                scratch: run + "/scratch.ext4", signIn: run + "/signin.ext4", addons: [run + "/addon.erofs"]),
            vsockPath: run + "/v.sock")
        #expect(try booted.configuration().get() + Data("\n".utf8) == proof)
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
        var disk = machine
        disk.disks.home = "home.ext4"
        #expect(disk.configuration() == .failure(.notAbsolute("home.ext4")))
        var addon = machine
        addon.disks.signIn = nil
        #expect(addon.configuration() == .failure(.addonWithoutSignIn))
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
