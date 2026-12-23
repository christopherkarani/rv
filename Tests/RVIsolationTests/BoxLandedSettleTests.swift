import Foundation
import Testing

@testable import RVIsolation

/// A file you put back on the Mac after a box landed (`git checkout`,
/// `rv undo`) must reach the box at its next start, and never come home
/// again from the box's old copy. Runs the real `rv-box-init` refresh
/// after ``BoxLandedSettle/script`` (GNU find and sha256sum, as the guest
/// has).
@Suite struct BoxLandedSettleTests {
    static let guestInit = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Packages/rv-microvm/image/guest-init/rv-box-init").path

    static var hasGNUTools: Bool {
        run("/bin/sh", ["-c", "find . -maxdepth 0 -printf '' && command -v sha256sum"]) == 0
    }

    @discardableResult
    static func run(_ tool: String, _ arguments: [String], path: String? = nil) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        if let path { environment["PATH"] = path + ":" + (environment["PATH"] ?? "/usr/bin:/bin") }
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// A seeded box: `mac` is the folder, `tree` the box's copy.
    struct Box {
        let root: URL
        var mac: String { root.appendingPathComponent("mac").path }
        var tree: String { root.appendingPathComponent("tree").path }
        var state: String { root.appendingPathComponent(".rv-synced").path }
        var stubs: String { root.appendingPathComponent("stubs").path }

        init(files: [String: String]) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-settle-\(UUID().uuidString)")
            try FileManager.default.createDirectory(atPath: root.appendingPathComponent("mac").path, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: root.appendingPathComponent("stubs").path, withIntermediateDirectories: true)
            for tool in ["chown", "sync", "mount", "umount"] {
                let stub = "\(stubs)/\(tool)"
                try "#!/bin/sh\nexit 0\n".write(toFile: stub, atomically: true, encoding: .utf8)
                chmod(stub, 0o755)
            }
            for (name, text) in files { try write(mac, name, text) }
            let seeded = root.appendingPathComponent(".seeded").path
            #expect(step("seed\t\(mac)\t\(tree)\t\(seeded)") == 0)
        }

        func write(_ side: String, _ name: String, _ text: String) throws {
            try text.write(toFile: "\(side)/\(name)", atomically: false, encoding: .utf8)
        }

        func read(_ side: String, _ name: String) -> String? {
            try? String(contentsOfFile: "\(side)/\(name)", encoding: .utf8)
        }

        func step(_ line: String) -> Int32 {
            let plan = root.appendingPathComponent("plan-\(UUID().uuidString)").path
            _ = FileManager.default.createFile(atPath: plan, contents: Data((line + "\n").utf8))
            return BoxLandedSettleTests.run(BoxLandedSettleTests.guestInit, [plan], path: stubs)
        }

        func refresh() -> Int32 { step("refresh\t\(mac)\t\(tree)\t\(state)") }

        /// The box's work landed: the Mac now holds the box's tree.
        func land() {
            #expect(BoxLandedSettleTests.run("/bin/sh", ["-c", "rm -rf \"$1\" && cp -a \"$2\" \"$1\"", "land", mac, tree]) == 0)
        }

        /// What a boot after a landing runs before `rv-box-init`.
        func settle() -> Int32 {
            BoxLandedSettleTests.run("/bin/sh", ["-c", BoxLandedSettle.script, "rv-box-settle", tree, state, "/bin/true"])
        }
    }

    @Test(.enabled(if: hasGNUTools)) func whatYouPutBackOnTheMacReachesTheBoxAfterALanding() throws {
        let box = try Box(files: ["README.md": "a\n", "old.txt": "o\n", "edit.txt": "e\n", "keep.txt": "k\n"])
        defer { try? FileManager.default.removeItem(at: box.root) }
        // The agent's run: one edit, one new file, one deletion, all landed.
        try box.write(box.tree, "README.md", "a\npi\n")
        try box.write(box.tree, "edit.txt", "box\n")
        try box.write(box.tree, "new.txt", "n\n")
        try FileManager.default.removeItem(atPath: "\(box.tree)/old.txt")
        box.land()
        #expect(box.settle() == 0)
        // You take some of it back on the Mac, and edit another file.
        try box.write(box.mac, "README.md", "a\n")
        try box.write(box.mac, "old.txt", "o\n")
        try FileManager.default.removeItem(atPath: "\(box.mac)/new.txt")
        try box.write(box.mac, "edit.txt", "mac\n")
        #expect(box.refresh() == 0)
        #expect(box.read(box.tree, "README.md") == "a\n")
        #expect(box.read(box.tree, "old.txt") == "o\n")
        #expect(box.read(box.tree, "new.txt") == nil)
        #expect(box.read(box.tree, "edit.txt") == "mac\n")
        #expect(box.read(box.tree, "keep.txt") == "k\n")
    }

    /// Without the settle the box keeps its old edit: the bug this fixes.
    @Test(.enabled(if: hasGNUTools)) func withoutTheSettleTheBoxKeepsTheRevertedEdit() throws {
        let box = try Box(files: ["README.md": "a\n"])
        defer { try? FileManager.default.removeItem(at: box.root) }
        try box.write(box.tree, "README.md", "a\npi\n")
        box.land()
        try box.write(box.mac, "README.md", "a\n")
        #expect(box.refresh() == 0)
        #expect(box.read(box.tree, "README.md") == "a\npi\n")
    }

    /// Work the box did after the landing (it never came home) stays.
    @Test(.enabled(if: hasGNUTools)) func whatTheBoxChangesAfterTheSettleStaysItsOwn() throws {
        let box = try Box(files: ["README.md": "a\n"])
        defer { try? FileManager.default.removeItem(at: box.root) }
        box.land()
        #expect(box.settle() == 0)
        try box.write(box.tree, "README.md", "box later\n")
        #expect(box.refresh() == 0)
        #expect(box.read(box.tree, "README.md") == "box later\n")
    }

    /// A worktree the agent made inside the project lands as an empty
    /// folder: its uncommitted files are only in the box, and stay there.
    @Test(.enabled(if: hasGNUTools)) func aWorktreeMadeInTheBoxKeepsItsUncommittedFiles() throws {
        let box = try Box(files: ["README.md": "a\n"])
        defer { try? FileManager.default.removeItem(at: box.root) }
        for folder in ["fix/src", "plain"] {
            try FileManager.default.createDirectory(
                atPath: "\(box.tree)/.claude/worktrees/\(folder)", withIntermediateDirectories: true)
        }
        try box.write(box.tree, ".claude/worktrees/fix/.git", "gitdir: /Users/me/app/.git/worktrees/fix\n")
        try box.write(box.tree, ".claude/worktrees/fix/src/work.txt", "not committed\n")
        try box.write(box.tree, ".claude/worktrees/plain/.git", "gitdir: ../../../.git/modules/plain\n")
        try box.write(box.tree, ".claude/worktrees/plain/lib.txt", "lib\n")
        // The Mac gets the folder alone, and all of the other one, which you delete.
        box.land()
        for path in ["fix/.git", "fix/src", "plain/lib.txt"] {
            try FileManager.default.removeItem(atPath: "\(box.mac)/.claude/worktrees/\(path)")
        }
        #expect(box.settle() == 0)
        #expect(box.refresh() == 0)
        #expect(box.read(box.tree, ".claude/worktrees/fix/src/work.txt") == "not committed\n")
        #expect(box.read(box.tree, ".claude/worktrees/fix/.git") != nil)
        #expect(box.read(box.tree, ".claude/worktrees/plain/lib.txt") == nil)
    }

    @Test(.enabled(if: hasGNUTools)) func theSettleNeverWritesThroughALinkedState() throws {
        let box = try Box(files: ["README.md": "a\n"])
        defer { try? FileManager.default.removeItem(at: box.root) }
        let outside = box.root.appendingPathComponent("outside").path
        try "x".write(toFile: outside, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(atPath: box.state)
        try FileManager.default.createSymbolicLink(atPath: box.state, withDestinationPath: outside)
        // It still runs the init after it.
        #expect(box.settle() == 0)
        #expect(try String(contentsOfFile: outside, encoding: .utf8) == "x")
    }

    @Test func theInitRunsAfterTheSettleWithItsOwnArguments() {
        let argv = BoxLandedSettle.initArguments(["/usr/local/sbin/rv-box-init", "/run/rv/box/plan"])
        #expect(argv.prefix(2) == ["/bin/sh", "-c"])
        #expect(argv.suffix(4) == [
            BoxGuestPlan.projectTree, BoxGuestPlan.syncState, "/usr/local/sbin/rv-box-init", "/run/rv/box/plan",
        ])
    }

    @Test func aBootClaimsTheMarkUntilItSucceeds() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-settle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = BoxProjectVMLayout(stateRoot: root.path, project: try #require(BoxProjectID(String(repeating: "ab", count: 16))))
        #expect(BoxLandedSettle.claim(layout: layout) == false)
        try FileManager.default.createDirectory(atPath: layout.homecoming, withIntermediateDirectories: true)
        // An agent ran and its work came home whole (``BoxHomeProof``).
        #expect(BoxHomeProof.agentStarts(layout: layout))
        let session = try #require(BoxHomeProof.session(layout: layout))
        #expect(BoxHomeProof.write(session, to: layout.homecomingLanded))
        #expect(BoxLandedSettle.claim(layout: layout))
        // A failed boot: the next one settles too.
        #expect(BoxLandedSettle.claim(layout: layout))
        BoxLandedSettle.finish(layout: layout)
        #expect(BoxLandedSettle.claim(layout: layout) == false)
    }
}
