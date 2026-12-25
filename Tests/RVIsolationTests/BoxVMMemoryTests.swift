import Testing
@testable import RVIsolation

/// Real memory, not the allowance: the VM process is found by the box disk
/// it holds open (Lighter rv boxes item 1).
@Suite("Box VM real memory")
struct BoxVMMemoryTests {
    @Test func theProjectDiskNamesTheBox() {
        let id = String(repeating: "ab", count: 16)
        #expect(BoxVMMemory.boxID(diskPath: "/Users/me/.config/rv/microvm/projects/\(id)/project.ext4") == id)
        // Its other disks, the shared system disk, and odd ids name nothing.
        #expect(BoxVMMemory.boxID(diskPath: "/Users/me/.config/rv/microvm/projects/\(id)/home.ext4") == nil)
        #expect(BoxVMMemory.boxID(diskPath: "/tmp/rvbox-41336-e549f56e/rootfs.ext4") == nil)
        #expect(BoxVMMemory.boxID(diskPath: "/x/projects/NOT-HEX/project.ext4") == nil)
        #expect(BoxVMMemory.boxID(diskPath: "/x/other/\(id)/project.ext4") == nil)
    }

    @Test func aFirecrackerNamesItsBoxByWhatItWasStartedWith() {
        let id = String(repeating: "ab", count: 16)
        func box(_ arguments: [String]) -> String? { BoxVMMemory.boxID(firecracker: arguments) }
        let machine = "/home/me/.config/rv/microvm/projects/\(id)/boot/machine.json"
        #expect(box(["firecracker", "--no-api", "--config-file", machine]) == id)
        #expect(box(["other", "--no-api", "--config-file", machine]) == nil)
        #expect(box(["firecracker", "--config-file"]) == nil)
        #expect(box(["firecracker", "--config-file", "/x/projects/NOT-HEX/boot/machine.json"]) == nil)
        #expect(box(["firecracker", "--config-file", "/x/projects/\(id)/machine.json"]) == nil)
        #expect(box([]) == nil)
    }

    @Test func aProjectFolderNamesTheSameBoxTheHolderDoes() {
        #expect(BoxVMMemory.boxID(project: "/no/such/folder")
            == BoxProjectIdentity.id(forCanonicalProject: "/no/such/folder")?.rawValue)
    }

    @Test func bytesRoundToTheNearestMebibyte() {
        #expect(BoxVMMemory.mebibytes(1_042_597_904) == 994)
        #expect(BoxVMMemory.mebibytes(0) == 0)
        #expect(BoxVMMemory.mebibytes((1 << 20) - 1) == 1)
    }
}
