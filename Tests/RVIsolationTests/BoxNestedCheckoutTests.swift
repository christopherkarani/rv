#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing

@testable import RVIsolation

/// Other checkouts agents leave inside a project (`.claude/worktrees`,
/// `.worktrees`): a box copy holds each folder but none of its contents,
/// and the review reads it as empty on both sides.
@Suite("Box copy leaves other checkouts out")
struct BoxNestedCheckoutTests {
    static func marker(_ text: String) -> Bool { BoxGuestPlan.isLinkedWorktreeMarker(Array(text.utf8)) }

    @Test func aLinkedWorktreesGitFileIsAMarker() {
        #expect(Self.marker("gitdir: /Users/me/rv/.git/worktrees/feature-x\n"))
        #expect(Self.marker("gitdir: ../../.git/worktrees/pr779\r\n"))
        #expect(Self.marker("gitdir:/repo/.git/worktrees/a/"))
    }

    @Test func submodulesNestedClonesAndOddFilesAreNotMarkers() {
        #expect(Self.marker("gitdir: ../.git/modules/lib\n") == false, "a submodule keeps its source")
        #expect(Self.marker("gitdir: /repo/worktrees\n") == false)
        #expect(Self.marker("gitdir: /repo/.git/worktrees/..\n") == false)
        #expect(Self.marker("gitdir: \n") == false)
        #expect(Self.marker("ref: refs/heads/main\n") == false)
        #expect(Self.marker("gitdir: /repo/.git/worktrees/a\nmore\n") == false)
        #expect(Self.marker("") == false)
        let long = "gitdir: /" + String(repeating: "a", count: BoxGuestPlan.maximumGitMarkerBytes) + "/worktrees/x"
        #expect(Self.marker(long) == false)
    }

    @Test func theSizeAndTheReviewReadAnotherCheckoutAsEmpty() throws {
        let base = try BoxReviewFixesTests.tree()
        defer { try? FileManager.default.removeItem(at: base) }
        let saved = base.appendingPathComponent("saved")
        let box = base.appendingPathComponent("box")
        for root in [saved, box] {
            try BoxReviewFixesTests.put(root, "Sources/main.swift", "print(1)\n")
            try BoxReviewFixesTests.put(root, "lib/.git", "gitdir: ../.git/modules/lib\n")
            try BoxReviewFixesTests.put(root, "lib/lib.swift", "let lib = 1\n")
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(".claude/worktrees/feature"), withIntermediateDirectories: true)
        }
        // Your Mac holds the other checkout; the box copy holds its folder alone.
        try BoxReviewFixesTests.put(saved, ".claude/worktrees/feature/.git", "gitdir: \(saved.path)/.git/worktrees/feature\n")
        try BoxReviewFixesTests.put(saved, ".claude/worktrees/feature/Sources/main.swift", "print(2)\n")
        try BoxReviewFixesTests.put(saved, ".claude/worktrees/feature/README.md", "other branch\n")

        let size = BoxCopySize.measure(saved.path)
        #expect(size.files == 3, "main.swift and the submodule's two files; nothing inside the other checkout")

        let review = try BoxHomecomingScan.review(savedRoot: saved.path, boxRoot: box.path, startedAt: Date.distantPast).get()
        let paths = Set((review.items.flatMap(\.changes) + review.yours).map(\.relative))
        #expect(paths.contains { $0.hasPrefix(".claude/worktrees/feature/") } == false, "never listed as removed")
    }

    /// One the agent made in the box: still an empty folder, but named.
    @Test func aCheckoutMadeInTheBoxIsNamedInTheReview() throws {
        let base = try BoxReviewFixesTests.tree()
        defer { try? FileManager.default.removeItem(at: base) }
        let saved = base.appendingPathComponent("saved")
        let box = base.appendingPathComponent("box")
        for root in [saved, box] { try BoxReviewFixesTests.put(root, "a.txt", "a\n") }
        try BoxReviewFixesTests.put(saved, ".worktrees/mine/.git", "gitdir: \(saved.path)/.git/worktrees/mine\n")
        try FileManager.default.createDirectory(
            at: box.appendingPathComponent(".worktrees/mine"), withIntermediateDirectories: true)
        try BoxReviewFixesTests.put(box, ".claude/worktrees/fix/.git", "gitdir: /p/.git/worktrees/fix\n")
        try BoxReviewFixesTests.put(box, ".claude/worktrees/fix/work.txt", "not committed\n")
        let review = try BoxHomecomingScan.review(savedRoot: saved.path, boxRoot: box.path, startedAt: Date.distantPast).get()
        #expect(review.checkouts == [".claude/worktrees/fix"])
        #expect(review.items.flatMap(\.changes).contains { $0.relative.hasSuffix("work.txt") } == false)
    }

    @Test func aProjectThatIsItselfAWorktreeKeepsItsContents() throws {
        let base = try BoxReviewFixesTests.tree()
        defer { try? FileManager.default.removeItem(at: base) }
        try BoxReviewFixesTests.put(base, ".git", "gitdir: /repo/.git/worktrees/this\n")
        try BoxReviewFixesTests.put(base, "Sources/main.swift", "print(1)\n")
        let size = BoxCopySize.measure(base.path)
        #expect(size.files == 2)
    }

    #if os(macOS)
    /// The walk every Mac-side copy, snapshot and publish reads names
    /// through: the copy holds the other checkout's folder and nothing in
    /// it, and the two trees list the same names, so publish has nothing
    /// of the real checkout to write or remove.
    @Test func theCopyAndTheSnapshotHoldTheFolderAlone() throws {
        let root = try BoxReviewFixesTests.tree()
        let destination = try BoxReviewFixesTests.tree()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: destination)
        }
        try BoxReviewFixesTests.put(root, "Sources/main.swift", "print(1)\n")
        try BoxReviewFixesTests.put(root, "lib/.git", "gitdir: ../.git/modules/lib\n")
        try BoxReviewFixesTests.put(root, "lib/lib.swift", "let lib = 1\n")
        try BoxReviewFixesTests.put(root, ".worktrees/pr779/.git", "gitdir: \(root.path)/.git/worktrees/pr779\n")
        try BoxReviewFixesTests.put(root, ".worktrees/pr779/Sources/main.swift", "print(2)\n")

        let sourceFD = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        let destinationFD = open(destination.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        defer {
            if sourceFD >= 0 { close(sourceFD) }
            if destinationFD >= 0 { close(destinationFD) }
        }
        try #require(sourceFD >= 0 && destinationFD >= 0)
        var rootStatus = stat()
        try #require(fstat(sourceFD, &rootStatus) == 0)
        let device = UInt64(rootStatus.st_dev)

        let sourceTree = try #require(collectTree(root: sourceFD, checkDevice: device))
        #expect(sourceTree[".worktrees/pr779"]?.kind == .directory)
        #expect(sourceTree.keys.contains { $0.hasPrefix(".worktrees/pr779/") } == false)
        #expect(sourceTree["lib/lib.swift"] != nil, "a submodule keeps its source")

        #expect(copyTree(from: sourceFD, to: destinationFD, expectDevice: device))
        let copiedTree = try #require(collectTree(root: destinationFD, checkDevice: device))
        #expect(Set(copiedTree.keys) == Set(sourceTree.keys))
        #expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent(".worktrees/pr779/.git").path) == false)
    }
    #endif
}
