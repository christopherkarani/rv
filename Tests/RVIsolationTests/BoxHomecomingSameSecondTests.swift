import Foundation
import Testing
@testable import RVIsolation

/// A tar header keeps whole seconds: an edit of the same length in the
/// second a file was last written has the same size and mtime.
@Suite("Edits a file's size and mtime don't show")
struct BoxHomecomingSameSecondTests {
    /// The guest and the box volume with `a` in both, written at `date`.
    private struct World {
        let base: URL
        var guest: URL { base.appendingPathComponent("guest") }
        var box: URL { base.appendingPathComponent("box") }
        let date: Date

        init(at date: Date = Date()) throws {
            base = try BoxReviewFixesTests.tree()
            self.date = Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
            for root in [guest, box] { try write(root, "one\n") }
        }

        func write(_ root: URL, _ text: String) throws {
            try BoxReviewFixesTests.put(root, "a", text)
            try FileManager.default.setAttributes(
                [.modificationDate: date], ofItemAtPath: root.appendingPathComponent("a").path)
        }

        func comeHome(_ baseline: [String: BoxVMHomecoming.Stamp]) throws -> [String: BoxVMHomecoming.Stamp] {
            let handle = try FileHandle(forReadingFrom: try BoxReviewFixesTests.guestTar(guest))
            defer { try? handle.close() }
            return try BoxVMHomecoming.apply(archive: handle.fileDescriptor, boxRoot: box.path, baseline: baseline).get().baseline
        }

        func text() throws -> String { try BoxReviewFixesTests.text(box, "a") }
        func remove() { try? FileManager.default.removeItem(at: base) }
    }

    @Test func oneRightAfterTheLaunchComesHome() throws {
        let world = try World()
        defer { world.remove() }
        let baseline = try #require(BoxVMHomecoming.stamps(of: world.box.path))
        try world.write(world.guest, "two\n")
        let next = try world.comeHome(baseline)
        #expect(try world.text() == "two\n")
        // And one right after that homecoming.
        try world.write(world.guest, "six\n")
        _ = try world.comeHome(next)
        #expect(try world.text() == "six\n")
    }

    /// The agent left the file alone: the edit you made since stays.
    @Test func aNewFileTheAgentLeftAloneIsNotTurnedBack() throws {
        let world = try World()
        defer { world.remove() }
        let baseline = try #require(BoxVMHomecoming.stamps(of: world.box.path))
        try world.write(world.box, "own\n")
        let next = try world.comeHome(baseline)
        #expect(try world.text() == "own\n")
        #expect(next["a"]?.digest == baseline["a"]?.digest && next["a"]?.digest != nil)
        _ = try world.comeHome(next)
        #expect(try world.text() == "own\n")
    }

    /// Only the files written just now are read: a launch does not read the
    /// whole project.
    @Test func anOldFileHasNoDigest() throws {
        let world = try World(at: Date().addingTimeInterval(-3_600))
        defer { world.remove() }
        let baseline = try #require(BoxVMHomecoming.stamps(of: world.box.path))
        #expect(baseline["a"] != nil && baseline["a"]?.digest == nil)
        #expect(try world.comeHome(baseline)["a"]?.digest == nil)
    }

    /// A record an older rv left has no digests.
    @Test func anOlderRecordIsStillRead() throws {
        let old = Data(#"{"a":{"kind":"f","mode":420,"size":4,"mtime":1700000000}}"#.utf8)
        let stamp = try #require(try JSONDecoder().decode([String: BoxVMHomecoming.Stamp].self, from: old)["a"])
        #expect(stamp == BoxVMHomecoming.Stamp(kind: .file, mode: 420, size: 4, mtime: 1_700_000_000))
    }
}
