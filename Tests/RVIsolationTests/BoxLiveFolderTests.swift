import Foundation
import Testing
@testable import RVIsolation

/// Items 1 and 4: the live folder's host half and the big-folder skips.
@Suite("Box live folder and copy size")
struct BoxLiveFolderTests {
    private static func tree() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-copy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private static func write(_ root: URL, _ relative: String, bytes: Int) throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x61, count: bytes).write(to: url)
    }

    // MARK: guest init output

    @Test func ownerLinesAreTheRefreshSummaryOnly() {
        let text = "rv-box-init: left x alone\nrv: brought your folder's changes into the box (2 updated, 0 removed)\nnoise\n"
            + "rv: kept the box's own version of a.txt, changed in the box and in your folder\n"
        #expect(BoxGuestInitOutput.ownerLines(text) == [
            "brought your folder's changes into the box (2 updated, 0 removed)",
            "kept the box's own version of a.txt, changed in the box and in your folder",
        ])
        #expect(BoxGuestInitOutput.ownerLines(String(repeating: "rv: x\n", count: 9)).count == 4)
        #expect(BoxGuestInitOutput.ownerLines("") == [])
    }

    @Test func anOldGuestInitIsNamedAsAnOldImage() {
        #expect(BoxGuestInitOutput.outdatedImage("rv-box-init: line 4: unknown step refresh")?.contains("rv-microvm prepare") == true)
        #expect(BoxGuestInitOutput.outdatedImage("rv-box-init: cannot read plan") == nil)
    }

    // MARK: skipped folders everywhere

    @Test func homecomingNeverBringsASkippedFolderHome() {
        #expect(BoxVMHomecoming.isExcluded("web/.next/cache/x"))
        #expect(BoxVMHomecoming.isExcluded("node_modules"))
        #expect(BoxVMHomecoming.isExcluded("pkg/__pycache__/m.pyc"))
        #expect(!BoxVMHomecoming.isExcluded("dist/app.js"))
        #expect(!BoxVMHomecoming.isExcluded("src/next.ts"))
    }

    @Test func theReviewNeitherListsNorComparesSkippedFolders() throws {
        let saved = try Self.tree()
        let box = try Self.tree()
        defer {
            try? FileManager.default.removeItem(at: saved)
            try? FileManager.default.removeItem(at: box)
        }
        try Self.write(saved, "src/a.txt", bytes: 3)
        try Self.write(box, "src/a.txt", bytes: 3)
        // On the Mac only (never copied), and made in the box only.
        try Self.write(saved, "node_modules/left/index.js", bytes: 10)
        try Self.write(saved, "web/.build/out.o", bytes: 10)
        // `target` is build output only beside a build file (Cargo.toml here, on both sides).
        try Self.write(saved, "web/Cargo.toml", bytes: 0)
        try Self.write(box, "web/Cargo.toml", bytes: 0)
        try Self.write(box, "web/target/debug/app", bytes: 10)
        let review = try BoxHomecomingScan.review(savedRoot: saved.path, boxRoot: box.path, startedAt: Date()).get()
        #expect(review.isEmpty)
        let walked = try BoxHomecomingScan.walk(saved.path, budget: 100, skipAtRoot: { _ in false }).get()
        #expect(walked.keys.allSatisfy { !$0.contains("node_modules") && !$0.contains(".build") })
        let stamps = try BoxHomecomingScan.stamps(saved.path).get()
        #expect(stamps.keys.allSatisfy { !$0.contains("node_modules") && !$0.contains(".build") })
    }

    // MARK: copy size (item 4)

    @Test func theCopySizeLeavesSkippedFoldersAndLinksOut() throws {
        let root = try Self.tree()
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.write(root, "src/main.swift", bytes: 100)
        try Self.write(root, ".env", bytes: 20)
        try Self.write(root, "node_modules/big/blob", bytes: 5000)
        try Self.write(root, "pkg/.build/debug/obj", bytes: 5000)
        // `target` beside Cargo.toml is skipped; the empty Cargo.toml itself is copied.
        try Self.write(root, "crate/Cargo.toml", bytes: 0)
        try Self.write(root, "crate/target/release/bin", bytes: 5000)
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("loop").path, withDestinationPath: "/")
        let size = BoxCopySize.measure(root.path)
        #expect(size == BoxCopySize(bytes: 120, files: 3, complete: true))
        #expect(BoxAgentPreflight.treeBytes(root.path) == 120)
        // A folder named `target` with no build file beside it is content and is copied.
        try Self.write(root, "docs/target/page.md", bytes: 7)
        #expect(BoxCopySize.measure(root.path) == BoxCopySize(bytes: 127, files: 4, complete: true))
        let capped = BoxCopySize.measure(root.path, maxNames: 2)
        #expect(capped.complete == false)
    }

    @Test func aSmallCopySaysNothing() {
        let size = BoxCopySize(bytes: BoxLargeCopy.warnBytes, files: 10, complete: true)
        #expect(BoxLargeCopy.decide(size, isTerminal: true, acceptedBytes: nil) == .proceed)
    }

    @Test func aHugeCopyAsksOnceAtATerminal() throws {
        let size = BoxCopySize(bytes: 27_000_000_000, files: 10, complete: true)
        guard case .ask(let warning, let question) = BoxLargeCopy.decide(size, isTerminal: true, acceptedBytes: nil) else {
            Issue.record("expected a question")
            return
        }
        #expect(warning.contains("27 GB"))
        #expect(warning.contains("node_modules"))
        #expect(question.contains("[Y/n]"))
        // Said yes before: only said. Doubled since: asked again.
        #expect(BoxLargeCopy.decide(size, isTerminal: true, acceptedBytes: 20_000_000_000) == .warn(warning))
        if case .ask = BoxLargeCopy.decide(size, isTerminal: true, acceptedBytes: 10_000_000_000) {} else {
            Issue.record("a copy more than twice the accepted size asks again")
        }
        // No terminal: said, then on (the default is yes).
        #expect(BoxLargeCopy.decide(size, isTerminal: false, acceptedBytes: nil) == .warn(warning))
        let partial = BoxCopySize(bytes: 3_000_000_000, files: 10, complete: false)
        #expect(BoxLargeCopy.warningLine(partial).contains("3.0 GB or more"))
    }

    @Test func theAnswerDefaultsToYesButEndOfInputIsNo() {
        #expect(BoxLargeCopy.accepts(""))
        #expect(BoxLargeCopy.accepts("  Y "))
        #expect(BoxLargeCopy.accepts("yes"))
        #expect(!BoxLargeCopy.accepts("n"))
        #expect(!BoxLargeCopy.accepts("no"))
        #expect(!BoxLargeCopy.accepts("q"))
        #expect(!BoxLargeCopy.accepts(nil))
    }

    @Test func aYesIsKeptPerProject() throws {
        let config = try Self.tree()
        defer { try? FileManager.default.removeItem(at: config) }
        #expect(BoxLargeCopy.acceptedBytes(configDirectory: config, project: "/Users/me/rv") == nil)
        BoxLargeCopy.recordAccepted(
            BoxCopySize(bytes: 27_000_000_000, files: 1, complete: true), configDirectory: config, project: "/Users/me/rv")
        #expect(BoxLargeCopy.acceptedBytes(configDirectory: config, project: "/Users/me/rv") == 27_000_000_000)
        #expect(BoxLargeCopy.acceptedBytes(configDirectory: config, project: "/Users/me/other") == nil)
    }
}
