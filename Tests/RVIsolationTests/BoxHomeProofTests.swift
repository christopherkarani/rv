import Foundation
import Testing

@testable import RVIsolation

/// Work that never left a box's VM is never recorded as landed, whatever
/// broke on the way, and the box's next start keeps it. Real archives, the
/// real landing, and the guest's own `rv-box-init` for the next start.
@Suite("A box's work counts as home only when all of it came")
struct BoxHomeProofTests {
    typealias World = BoxLandingTests.World
    typealias Trees = BoxReviewFixesTests

    /// A box whose VM an agent works in: `guest` is the VM's tree.
    struct Box {
        let world: World
        let layout: BoxProjectVMLayout
        let session: String
        var guest: URL { world.root.appendingPathComponent("guest") }

        init() throws {
            world = try World(original: ["a.txt": "one\n"], agent: [:])
            layout = try #require(BoxVMHomecoming.layout(configDirectory: world.config, workspace: world.box))
            try FileManager.default.createDirectory(atPath: layout.homecoming, withIntermediateDirectories: true)
            BoxVMHomecoming.recordFirstCopy(layout: layout, boxRoot: world.box)
            #expect(BoxHomeProof.agentStarts(layout: layout))
            session = try #require(BoxHomeProof.session(layout: layout))
            // Another size: a stamp is size, mode and whole seconds.
            try Trees.put(guest, "a.txt", "from the VM\n")
            try Trees.put(guest, "new.txt", "new\n")
        }

        /// The holder's export, as it ends: the archive in place.
        func export() throws {
            try? FileManager.default.removeItem(atPath: layout.homecomingArchive)
            try FileManager.default.moveItem(
                at: try Trees.guestTar(guest), to: URL(fileURLWithPath: layout.homecomingArchive))
        }

        func bringHome() -> String? { BoxVMHomecoming.bringHome(layout: layout, boxRoot: world.box) }

        /// Lands, and expects the box's next boot to keep what is only in it.
        func landsWithWorkLeft(files: Int = 0, _ comment: Comment, at place: SourceLocation = #_sourceLocation) {
            guard case .landed(let record, _) = BoxLanding.run(world.machine()) else {
                Issue.record("expected a landing", sourceLocation: place)
                return
            }
            #expect(record.files == files, comment, sourceLocation: place)
            #expect(record.leftInBox == true, comment, sourceLocation: place)
            #expect(world.log.records() == [record], sourceLocation: place)
            #expect(BoxLandedSettle.claim(layout: layout) == false, comment, sourceLocation: place)
        }
    }

    @Test func workThatCameHomeWholeIsLanded() throws {
        let box = try Box()
        try box.export()
        BoxHomeProof.exported(layout: box.layout, session: box.session)
        #expect(box.bringHome()?.contains("rv review") == true)
        guard case .landed(let record, _) = BoxLanding.run(box.world.machine()) else {
            Issue.record("expected a landing")
            return
        }
        #expect(record.files == 2 && record.leftInBox == nil)
        #expect(BoxLandedSettle.claim(layout: box.layout))
    }

    /// The last run out exports again only when nothing newer left the VM.
    @Test func anExportCountsForTheStartItCovers() throws {
        let box = try Box()
        #expect(BoxHomeProof.agentStarts(layout: box.layout))
        let session = try #require(BoxHomeProof.session(layout: box.layout))
        #expect(BoxHomeProof.isExported(layout: box.layout, session: session) == false)
        BoxHomeProof.exported(layout: box.layout, session: session)
        #expect(BoxHomeProof.isExported(layout: box.layout, session: session))
        _ = BoxHomeProof.claimExported(layout: box.layout)
        BoxHomeProof.cameHome(layout: box.layout, session: session)
        #expect(BoxHomeProof.isExported(layout: box.layout, session: session))
        #expect(BoxHomeProof.agentStarts(layout: box.layout))
        let next = try #require(BoxHomeProof.session(layout: box.layout))
        #expect(BoxHomeProof.isExported(layout: box.layout, session: next) == false)
    }

    @Test func aMissingExportIsNotHome() throws {
        let box = try Box()
        #expect(box.bringHome() == nil)
        box.landsWithWorkLeft("the VM crashed, or its holder was stopped, before the export")
    }

    @Test func anExportCutOffIsNotHome() throws {
        let box = try Box()
        try box.export()
        // Cut short, though the holder took it for whole.
        BoxHomeProof.exported(layout: box.layout, session: box.session)
        let archive = URL(fileURLWithPath: box.layout.homecomingArchive)
        try Data(contentsOf: archive).prefix(700).write(to: archive)
        #expect(box.bringHome()?.contains("could not") == true)
        box.landsWithWorkLeft("the archive ends early")
    }

    @Test func anExportThatDidNotAllGoInIsNotHome() throws {
        let box = try Box()
        try Trees.put(box.guest, "folder/b.txt", "b\n")
        // The folder can't be made in the box volume: nothing is written past it.
        try FileManager.default.createSymbolicLink(atPath: box.world.box + "/folder", withDestinationPath: "/nowhere")
        try FileManager.default.removeItem(at: box.guest.appendingPathComponent("folder"))
        let archive = try Trees.archive(box.world.root, [.file("a.txt", "two\n"), .file("folder/b.txt", "b\n")])
        try FileManager.default.moveItem(at: archive, to: URL(fileURLWithPath: box.layout.homecomingArchive))
        BoxHomeProof.exported(layout: box.layout, session: box.session)
        #expect(box.bringHome()?.contains("could not bring all") == true)
        #expect(BoxHomeProof.home(layout: box.layout) == nil)
        #expect(BoxHomeProof.isOutstanding(layout: box.layout))
    }

    @Test func aHomecomingStoppedPartWayIsNotHome() throws {
        let box = try Box()
        try box.export()
        BoxHomeProof.exported(layout: box.layout, session: box.session)
        // rv's host died after it claimed the archive.
        #expect(BoxHomeProof.claimExported(layout: box.layout) == box.session)
        try FileManager.default.removeItem(atPath: box.layout.homecomingArchive)
        box.landsWithWorkLeft("claimed, never applied")
    }

    /// rv's host died at any point of a homecoming: the next one does it
    /// again, whole.
    @Test(arguments: 0...3) func aHomecomingCutShortIsDoneAgain(step: Int) throws {
        let box = try Box()
        try box.export()
        BoxHomeProof.exported(layout: box.layout, session: box.session)
        #expect(BoxHomeProof.claimExported(layout: box.layout) == box.session)
        if step > 0 { #expect(rename(box.layout.homecomingArchive, box.layout.homecomingClaimed) == 0) }
        // Some of it was in, or all but its token.
        if step > 1 { try Trees.put(URL(fileURLWithPath: box.world.box), "new.txt", "new\n") }
        if step > 2 {
            try Trees.put(URL(fileURLWithPath: box.world.box), "a.txt", "from the VM\n")
            BoxVMHomecoming.recordFirstCopy(layout: box.layout, boxRoot: box.world.box)
        }
        #expect(BoxHomeProof.isOutstanding(layout: box.layout))
        guard case .landed(let record, _) = BoxLanding.run(box.world.machine()) else {
            Issue.record("expected a landing")
            return
        }
        #expect(record.files == 2 && record.leftInBox == nil)
        #expect(BoxLandedSettle.claim(layout: box.layout))
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: box.layout.homecoming)
                .contains { $0.hasPrefix("tree.") } == false)
    }

    /// A newer archive holds what the one cut short did.
    @Test func aNewerArchiveComesBeforeOneCutShort() throws {
        let box = try Box()
        try box.export()
        BoxHomeProof.exported(layout: box.layout, session: box.session)
        #expect(BoxHomeProof.claimExported(layout: box.layout) == box.session)
        #expect(rename(box.layout.homecomingArchive, box.layout.homecomingClaimed) == 0)
        try Trees.put(box.guest, "newer.txt", "newer\n")
        #expect(BoxHomeProof.agentStarts(layout: box.layout))
        let newer = try #require(BoxHomeProof.session(layout: box.layout))
        try box.export()
        BoxHomeProof.exported(layout: box.layout, session: newer)
        #expect(box.bringHome()?.contains("rv review") == true)
        #expect(FileManager.default.fileExists(atPath: box.world.box + "/newer.txt"))
        #expect(BoxHomeProof.home(layout: box.layout) == newer)
        #expect(box.bringHome() == nil)
    }

    /// Another agent was still in the box: its later edits are not in this
    /// archive, so the holder says nothing about what it covers.
    @Test func anExportWithAnotherAgentInTheBoxIsNotHome() throws {
        let box = try Box()
        try box.export()
        #expect(box.bringHome() != nil)
        box.landsWithWorkLeft(files: 2, "what came home lands; the rest is not claimed")
    }

    @Test func anAgentThatStartedSinceIsNotCovered() throws {
        let box = try Box()
        try box.export()
        BoxHomeProof.exported(layout: box.layout, session: box.session)
        #expect(BoxHomeProof.agentStarts(layout: box.layout))
        #expect(BoxHomeProof.session(layout: box.layout) != box.session)
        #expect(box.bringHome() != nil)
        box.landsWithWorkLeft(files: 2, "the second agent's work never came")
    }

    /// The box landed whole and stopped; a later agent worked in it before
    /// any boot took the mark.
    @Test func aLandedMarkIsVoidOnceAnotherAgentStarts() throws {
        let box = try Box()
        try box.export()
        BoxHomeProof.exported(layout: box.layout, session: box.session)
        #expect(box.bringHome() != nil)
        #expect(BoxVMHomecoming.markLanded(configDirectory: box.world.config, project: box.world.box))
        #expect(BoxHomeProof.agentStarts(layout: box.layout))
        #expect(BoxLandedSettle.claim(layout: box.layout) == false)
        #expect(FileManager.default.fileExists(atPath: box.layout.homecomingLandedClaimed) == false)
    }

    /// A box rv never ran an agent in has nothing outstanding to speak of.
    @Test func aBoxNoAgentRanInSaysNothing() throws {
        let world = try World(original: ["a.txt": "one\n"], agent: ["a.txt": "two\n"])
        guard case .landed(let record, _) = BoxLanding.run(world.machine()) else {
            Issue.record("expected a landing")
            return
        }
        #expect(record.files == 1 && record.leftInBox == nil)
    }

    @Test func anAgentStartThatCantBeRecordedIsRefused() throws {
        let box = try Box()
        try FileManager.default.removeItem(atPath: box.layout.homecoming)
        _ = FileManager.default.createFile(atPath: box.layout.homecoming, contents: nil)
        #expect(BoxHomeProof.agentStarts(layout: box.layout) == false)
    }

    /// No token to record it with, and none from an earlier start either.
    @Test(.enabled(if: getuid() != 0, "root writes to any folder")) func aFirstStartThatCantBeRecordedIsRefused() throws {
        let box = try Box()
        try FileManager.default.removeItem(atPath: box.layout.homecomingSession)
        #expect(chmod(box.layout.homecoming, 0o500) == 0)
        defer { chmod(box.layout.homecoming, 0o700) }
        #expect(BoxHomeProof.agentStarts(layout: box.layout) == false)
    }

    /// The agent already in the box still has work there, and its last
    /// export needs its token.
    @Test(.enabled(if: getuid() != 0, "root writes to any folder")) func aRefusedStartKeepsTheEarlierAgentsRecord() throws {
        let box = try Box()
        let running = try #require(BoxHomeProof.session(layout: box.layout))
        #expect(chmod(box.layout.homecoming, 0o500) == 0)
        defer { chmod(box.layout.homecoming, 0o700) }
        #expect(BoxHomeProof.agentStarts(layout: box.layout) == false)
        #expect(BoxHomeProof.session(layout: box.layout) == running)
        #expect(BoxHomeProof.isOutstanding(layout: box.layout))
    }

    /// The new token is in place, but a crash could bring back the old one:
    /// the folder it sits in can't be opened to sync it.
    @Test(.enabled(if: getuid() != 0, "root opens any folder")) func aStartWhoseRecordMayNotLastIsRefused() throws {
        let box = try Box()
        #expect(chmod(box.layout.homecoming, 0o300) == 0)
        defer { chmod(box.layout.homecoming, 0o700) }
        #expect(BoxHomeProof.agentStarts(layout: box.layout) == false)
        #expect(BoxHomeProof.isOutstanding(layout: box.layout))
    }

    /// The scenario of the report: a.txt edited and new.txt made in the VM,
    /// no export, a landing, then the next start.
    @Test(.enabled(if: BoxLandedSettleTests.hasGNUTools)) func theNextStartKeepsWorkThatNeverCameHome() throws {
        let proof = try Box()
        proof.landsWithWorkLeft("no export")
        let guest = try BoxLandedSettleTests.Box(files: ["a.txt": "one\n"])
        defer { try? FileManager.default.removeItem(at: guest.root) }
        try guest.write(guest.tree, "a.txt", "two\n")
        try guest.write(guest.tree, "new.txt", "new\n")
        if BoxLandedSettle.claim(layout: proof.layout) { #expect(guest.settle() == 0) }
        #expect(guest.refresh() == 0)
        #expect(guest.read(guest.tree, "a.txt") == "two\n")
        #expect(guest.read(guest.tree, "new.txt") == "new\n")
    }
}
