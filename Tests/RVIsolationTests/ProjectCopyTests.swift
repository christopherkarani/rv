#if os(Linux)
import CRVLinux
import Foundation
import Glibc
import RVDomain
// `timespec` is this module's or Glibc's, by which the compiler loads first.
import SwiftOverlayShims
import Testing
@testable import RVIsolation
// MemberImportVisibility files timespec members under the toolchain's shim
// module when another file of the same compiler run reads that one first.
import SwiftOverlayShims

/// rv's private copy of a project on Linux, and what opening one leaves.
@Suite("Project copy")
struct ProjectCopyTests {
    @Test func theCopyHoldsWhatTheProjectHolds() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("a.txt", "one\n", mode: 0o640)
        try fixture.write("bin/tool", "#!/bin/sh\n", mode: 0o755)
        try fixture.write("deep/er/f", "f")
        try fixture.write("empty", "")
        try #require(symlink("../a.txt", fixture.project + "/bin/link") == 0)
        try #require(symlink("/nowhere", fixture.project + "/dangling") == 0)
        try #require(chmod(fixture.project + "/deep", 0o555) == 0)
        let before = ProjectCopyFixture.state(fixture.project)
        let boundary = try fixture.open()
        defer { _ = boundary.discardAndRestore() }
        #expect(ProjectCopyFixture.state(boundary.boxRoot, inodes: false)
            == ProjectCopyFixture.state(fixture.project, inodes: false))
        #expect(ProjectCopyFixture.state(fixture.project) == before)
        #expect(boundary.leftOut.isEmpty)
        #expect(boundary.openingNotice == nil)
    }

    @Test func whenAFileWasWrittenIsKept() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("a", "one")
        let long = [timespec(tv_sec: 1_000_000_000, tv_nsec: 0), timespec(tv_sec: 1_000_000_001, tv_nsec: 5_000)]
        try #require(utimensat(AT_FDCWD, fixture.project + "/a", long, 0) == 0)
        let boundary = try fixture.open()
        defer { _ = boundary.discardAndRestore() }
        var info = stat()
        try #require(lstat(boundary.boxRoot + "/a", &info) == 0)
        #expect(info.st_mtim.tv_sec == 1_000_000_001 && info.st_mtim.tv_nsec == 5_000)
    }

    @Test func onlyItsOwnerGetsIn() throws {
        let fixture = try ProjectCopyFixture()
        let boundary = try fixture.open()
        defer { _ = boundary.discardAndRestore() }
        var folder = boundary.boxRoot
        while folder != fixture.config.path {
            var info = stat()
            try #require(lstat(folder, &info) == 0)
            #expect(info.st_mode & 0o777 == 0o700, "\(folder)")
            #expect(info.st_uid == geteuid())
            folder = (folder as NSString).deletingLastPathComponent
        }
    }

    @Test func aFileWithASecondNameIsCopiedApart() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("a", "one")
        try ProjectCopyFixture.write(fixture.outside, "store")
        try #require(link(fixture.outside, fixture.project + "/linked") == 0)
        try #require(link(fixture.project + "/a", fixture.project + "/b") == 0)
        let boundary = try fixture.open()
        defer { _ = boundary.discardAndRestore() }
        try ProjectCopyFixture.write(boundary.boxRoot + "/linked", "box")
        try ProjectCopyFixture.write(boundary.boxRoot + "/a", "box")
        #expect(ProjectCopyFixture.text(fixture.outside) == "store")
        #expect(fixture.text("linked") == "store" && fixture.text("a") == "one" && fixture.text("b") == "one")
        #expect(ProjectCopyFixture.text(boundary.boxRoot + "/b") == "one")
    }

    @Test func pipesAndSocketsStayOutAndTheOwnerIsTold() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("a", "one")
        try #require(mkfifo(fixture.project + "/pipe", 0o600) == 0)
        let boundary = try fixture.open()
        #expect(boundary.leftOut == [ProjectLeftOut(relative: "pipe", reason: .special)])
        #expect(boundary.openingNotice
            == "rv left \"pipe\" out of the box: it is a socket, pipe or device. The project keeps it.")
        try ProjectCopyFixture.write(boundary.boxRoot + "/a", "two")
        #expect(succeeds(boundary.publishAndRestore()))
        var info = stat()
        #expect(lstat(fixture.project + "/pipe", &info) == 0 && info.st_mode & S_IFMT == S_IFIFO)
        #expect(fixture.text("a") == "two")
    }

    @Test(.enabled(if: geteuid() != 0, "root reads everything")) func whatYouMayNotReadStaysOut() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("secret", "one", mode: 0)
        try fixture.write("closed/a", "one")
        try #require(chmod(fixture.project + "/closed", 0) == 0)
        let boundary = try fixture.open()
        #expect(boundary.leftOut == [
            ProjectLeftOut(relative: "closed", reason: .unreadable),
            ProjectLeftOut(relative: "secret", reason: .unreadable),
        ])
        #expect(boundary.openingNotice?.contains("left out 1 more") == true)
        // The box makes its own; yours is not written over.
        try ProjectCopyFixture.write(boundary.boxRoot + "/secret", "box")
        #expect(succeeds(boundary.publishAndRestore()) == false)
        #expect(boundary.publishOutcome == .rejected([.init(relative: "secret", reason: .unreadable)]))
        try #require(chmod(fixture.project + "/secret", 0o600) == 0)
        #expect(fixture.text("secret") == "one")
    }

    @Test func namesOfAnyKindGoBothWays() throws {
        let fixture = try ProjectCopyFixture()
        let names = ["x", "é", "e\u{301}", "a\nb", " ", "…", "-rf", "a\\b", "\u{1b}[31m"]
        let single = names.filter { $0 != "e\u{301}" }
        for name in single { try fixture.write(name, "one") }
        try fixture.write("f/x", "one")
        let boundary = try fixture.open()
        for name in single { try ProjectCopyFixture.write(boundary.boxRoot + "/" + name, "two") }
        try ProjectCopyFixture.write(boundary.boxRoot + "/f/x", "two")
        #expect(succeeds(boundary.publishAndRestore()))
        for name in single + ["f/x"] { #expect(fixture.text(name) == "two", "\(name.debugDescription)") }
    }

    @Test func aNameThatIsNotTextStaysOutUnharmed() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("a", "one")
        let odd: [CChar] = Array(fixture.project.utf8CString.dropLast()) + [0x2f, 0x62, -1, 0]
        let file = Glibc.open(odd, O_WRONLY | O_CREAT, 0o644)
        try #require(file >= 0)
        close(file)
        let boundary = try fixture.open()
        #expect(boundary.leftOut.map(\.reason) == [.name])
        try ProjectCopyFixture.write(boundary.boxRoot + "/a", "two")
        #expect(succeeds(boundary.publishAndRestore()))
        #expect(access(odd, F_OK) == 0)
    }

    @Test func buildFoldersAndOtherCheckoutsStayOut() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("package.json", "{}")
        try fixture.write("node_modules/dep/index.js", "x")
        try fixture.write("tree/.git", "gitdir: /elsewhere/.git/worktrees/tree\n")
        try fixture.write("tree/file", "x")
        let boundary = try fixture.open()
        #expect(ProjectCopyFixture.state(boundary.boxRoot).keys.sorted() == ["package.json", "tree"])
        // A box that never saw them removes neither.
        try #require(rmdir(boundary.boxRoot + "/tree") == 0)
        #expect(succeeds(boundary.publishAndRestore()))
        #expect(fixture.text("node_modules/dep/index.js") == "x" && fixture.text("tree/file") == "x")
    }

    @Test func gapsInAFileStayGaps() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("sparse", "start")
        let file = Glibc.open(fixture.project + "/sparse", O_WRONLY)
        try #require(file >= 0 && ftruncate(file, 64 << 20) == 0 && pwrite(file, "end", 3, 32 << 20) == 3)
        close(file)
        let boundary = try fixture.open()
        defer { _ = boundary.discardAndRestore() }
        #expect(fixture.text("sparse") == ProjectCopyFixture.text(boundary.boxRoot + "/sparse"))
        var info = stat()
        try #require(lstat(boundary.boxRoot + "/sparse", &info) == 0)
        #expect(info.st_size == 64 << 20)
        #expect(Int(info.st_blocks) * 512 < 8 << 20)
    }

    @Test(arguments: [true, false]) func everyWayOfCopyingGivesTheSameBytes(clones: Bool) throws {
        let fixture = try ProjectCopyFixture()
        let text = String(repeating: "0123456789abcdef", count: 200_000)
        try fixture.write("from", text)
        let from = Glibc.open(fixture.project + "/from", O_RDONLY)
        let to = Glibc.open(fixture.project + "/to", O_WRONLY | O_CREAT, 0o600)
        defer {
            close(from)
            close(to)
        }
        var content = FileContentCopy(spare: 0, clones: clones)
        try content.copy(from: from, to: to, size: text.utf8.count, name: "from")
        #expect(fixture.text("to") == text)
    }

    @Test func aFullDiskStopsTheCopy() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("from", "text")
        let from = Glibc.open(fixture.project + "/from", O_RDONLY)
        let to = Glibc.open(fixture.project + "/to", O_WRONLY | O_CREAT, 0o600)
        defer {
            close(from)
            close(to)
        }
        // More room to be left than any disk has.
        var content = FileContentCopy(spare: .max, clones: false)
        #expect(throws: ProjectTreeError.diskFull) {
            try content.copy(from: from, to: to, size: 4, name: "from")
        }
    }

    /// `Scripts/linux-project-copy-e2e.sh` puts the copies on a small disk.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RV_COPY_TEST_SMALL_DISK"] != nil, "needs a small disk"))
    func aDiskWithoutTheRoomRefusesInPlainWords() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("a", "text")
        let opened = ProjectCopyBoundary.open(project: fixture.project, configurationDirectory: fixture.config)
        guard case .failure(.resourceStagingFailed(let why)) = opened else {
            Issue.record("the small disk took the copy")
            return
        }
        #expect(why == "a private copy of the project: "
            + "it would leave less than 512 MB free on the disk that holds rv's folder")
        #expect(fixture.copies.isEmpty && fixture.text("a") == "text")
    }

    @Test func aStoppedCopyLeavesNothing() async throws {
        let fixture = try ProjectCopyFixture()
        for index in 0..<50 { try fixture.write("f\(index)", "x") }
        let (project, config) = (fixture.project, fixture.config)
        let outcome = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return ProjectCopyBoundary.open(project: project, configurationDirectory: config)
                .map { _ in "opened" }
        }.value
        #expect(throws: IsolationApplyError.cancelled) { try outcome.get() }
        #expect(fixture.copies.isEmpty)
    }

    @Test func rvsOwnFolderInsideTheProjectIsRefused() throws {
        let fixture = try ProjectCopyFixture()
        let opened = ProjectCopyBoundary.open(
            project: fixture.project, configurationDirectory: URL(fileURLWithPath: fixture.project + "/.config/rv"))
        #expect(throws: IsolationApplyError.workspacePathUnsafe) { _ = try opened.get() }
    }

    @Test func aFolderOpenToOthersIsClosedFirst() throws {
        let fixture = try ProjectCopyFixture()
        let boxes = fixture.config.path + "/boxes"
        try FileManager.default.createDirectory(atPath: boxes, withIntermediateDirectories: true)
        try #require(chmod(boxes, 0o777) == 0)
        let boundary = try fixture.open()
        defer { _ = boundary.discardAndRestore() }
        var info = stat()
        #expect(lstat(boxes, &info) == 0 && info.st_mode & 0o777 == 0o700)
    }

    @Test func theCopyKnowsWhenItIsNoLongerThere() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("a", "one")
        let boundary = try fixture.open()
        #expect(boundary.remainsEstablished())
        try #require(rename(boundary.boxRoot, boundary.boxRoot + "-aside") == 0)
        #expect(boundary.remainsEstablished() == false)
        try #require(mkdir(boundary.boxRoot, 0o700) == 0)
        try ProjectCopyFixture.write(boundary.boxRoot + "/a", "planted")
        #expect(boundary.remainsEstablished() == false)
        #expect(succeeds(boundary.publishAndRestore()) == false)
        #expect(fixture.text("a") == "one")
        #expect(succeeds(boundary.discardAndRestore()))
        #expect(ProjectCopyFixture.text(boundary.boxRoot + "/a") == "planted")
        #expect(ProjectCopyFixture.text(boundary.boxRoot + "-aside/a") == "one")
    }

    @Test func theRecordOfACopyReadsBackAsItWas() throws {
        let fixture = try ProjectCopyFixture()
        try fixture.write("a", "one")
        try fixture.write("d/x", "one", mode: 0o755)
        try #require(symlink("a", fixture.project + "/l") == 0)
        let boundary = try fixture.open()
        defer { _ = boundary.discardAndRestore() }
        let file = fixture.config.appendingPathComponent("snapshot.json")
        let written = try boundary.writeSnapshot(to: file).get()
        var info = stat()
        #expect(lstat(file.path, &info) == 0 && UInt64(info.st_ino) == written.inode && info.st_mode & 0o777 == 0o600)
        let read = try JSONDecoder().decode(ProjectCopySnapshot.self, from: Data(contentsOf: file))
        let names = try #require(read.baseline)
        #expect(names.keys.sorted() == ["a", "d", "d/x", "l"])
        #expect(names["d/x"]?.project.mode == 0o755)
        #expect(names["a"]?.copy.inode != names["a"]?.project.inode || names["a"]?.copy.device != names["a"]?.project.device)
        // The review asks whether your file is still the one the box started from.
        let review = try #require(BoxSnapshot.read(path: file.path, device: written.device, inode: written.inode))
        #expect(review.stamps["a"]?.inode == names["a"]?.project.inode && review.stamps["d"]?.kind == .directory)
    }

    @Test func descriptorsStayClearOfAChildsNumbers() throws {
        let fixture = try ProjectCopyFixture()
        let boundary = try fixture.open()
        #expect(boundary.heldDescriptors().count == 3)
        #expect(boundary.heldDescriptors().allSatisfy { $0 >= 16 && fcntl($0, F_GETFD) == FD_CLOEXEC })
        #expect(succeeds(boundary.discardAndRestore()))
        #expect(boundary.heldDescriptors().isEmpty && boundary.isReleased)
        #expect(fixture.copies.isEmpty)
    }
}

func succeeds<Failure>(_ result: Result<Void, Failure>) -> Bool {
    if case .success = result { true } else { false }
}
#endif
