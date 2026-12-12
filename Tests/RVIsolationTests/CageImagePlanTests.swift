import Foundation
import Testing
@testable import RVIsolation

/// Box-first 7.2 (where images live) and 7.5 (how big they may grow).
@Suite("CageImagePlan")
struct CageImagePlanTests {
    private let gib: UInt64 = 1024 * 1024 * 1024

    @Test func imagesLiveInRvsOwnFolder() {
        let folder = CageImagePlan.folder(configurationDirectory: URL(fileURLWithPath: "/Users/u/.config/rv"))
        #expect(folder.path == "/Users/u/.config/rv/boxes")
        #expect(CageImagePlan.imagePath(folder: folder, token: "abc123")
            == "/Users/u/.config/rv/boxes/rv-inode-abc123.sparseimage")
    }

    /// Leftovers, tidy and recovery match images by this name.
    @Test func theImageNameIsTheOneLeftoversMatch() {
        let path = CageImagePlan.imagePath(folder: URL(fileURLWithPath: "/b"), token: "t")
        let name = (path as NSString).lastPathComponent
        #expect(name.hasPrefix("rv-inode-") && name.hasSuffix(".sparseimage"))
    }

    /// The old ceiling, twice the project plus 1 GiB, filled on a fresh
    /// clone's first install. With room on the disk the box gets 64 GiB.
    @Test func aSmallProjectGetsRoomToBuild() {
        let ceiling = CageImagePlan.ceilingBytes(projectBytes: 50 * 1024 * 1024, freeBytes: 500 * gib)
        #expect(ceiling == 64 * gib)
        #expect(CageImagePlan.ceilingBytes(projectBytes: 1024, freeBytes: nil) == 64 * gib)
    }

    /// The box fills before the Mac does: at most three quarters of free.
    @Test func aFullDiskCapsTheCeiling() {
        #expect(CageImagePlan.ceilingBytes(projectBytes: 100 * 1024 * 1024, freeBytes: 20 * gib) == 15 * gib)
    }

    /// Never below the old floor, so nothing that started before refuses now.
    @Test func theOldFloorAlwaysHolds() {
        #expect(CageImagePlan.ceilingBytes(projectBytes: 10 * gib, freeBytes: 4 * gib) == 21 * gib)
        #expect(CageImagePlan.ceilingBytes(projectBytes: 40 * gib, freeBytes: 1000 * gib) == 81 * gib)
        #expect(CageImagePlan.ceilingBytes(projectBytes: 0, freeBytes: 0) == gib)
    }

    @Test func hugeNumbersDoNotOverflow() {
        #expect(CageImagePlan.ceilingBytes(projectBytes: .max, freeBytes: .max) == .max)
    }

    @Test func megabytesRoundUpWithAFloor() {
        #expect(CageImagePlan.megabytes(0) == 32)
        #expect(CageImagePlan.megabytes(64 * gib) == 65_536)
        #expect(CageImagePlan.megabytes(64 * gib + 1) == 65_537)
    }

    #if os(macOS)
    /// A home with no `.config` yet still gets rv's image folder, owner-only.
    /// It used to fail every cage launch (IdentityAmbientCredentialTests).
    @Test func aHomeWithoutConfigGetsTheFolder() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-cage-home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let configuration = home.appendingPathComponent(".config/rv", isDirectory: true)
        let folder = try #require(CageImagePlan.prepareFolder(configurationDirectory: configuration))
        #expect(folder.path == CageImagePlan.folder(configurationDirectory: configuration).path)
        let mode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
        #expect(mode == 0o700)
    }
    #endif
}
