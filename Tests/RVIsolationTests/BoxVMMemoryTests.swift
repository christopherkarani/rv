import Foundation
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

    #if os(macOS)
    /// Another app's VM can hold thousands of files open (22 Dec 2026:
    /// 9,998, which made `rv status` take up to 23 s).
    @Test func theBoxDiskIsFoundAmongManyOpenFiles() throws {
        let id = String(repeating: "cd", count: 16)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-vm-\(UUID().uuidString)")
        let box = root.appendingPathComponent("projects/\(id)")
        try FileManager.default.createDirectory(at: box, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var open: [FileHandle] = []
        defer { for handle in open { try? handle.close() } }
        func hold(_ url: URL, bytes: UInt64) throws {
            #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
            let handle = try FileHandle(forUpdating: url)
            open.append(handle)
            try handle.truncate(atOffset: bytes)
        }
        for index in 0..<50 { try hold(root.appendingPathComponent("source\(index)"), bytes: 10) }
        try hold(root.appendingPathComponent("other.ext4"), bytes: UInt64(BoxVMMemory.smallestDiskBytes))
        #expect(BoxVMMemory.boxHeld(by: getpid()) == nil)
        try hold(box.appendingPathComponent("project.ext4"), bytes: UInt64(BoxVMMemory.smallestDiskBytes))
        #expect(BoxVMMemory.boxHeld(by: getpid()) == id)
    }
    #endif
}
