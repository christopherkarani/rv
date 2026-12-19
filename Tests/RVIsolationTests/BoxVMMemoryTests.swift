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
