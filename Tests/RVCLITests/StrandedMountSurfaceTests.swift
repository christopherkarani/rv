import Foundation
import RVDomain
import Testing
@testable import RVCLI
#if os(macOS)
@testable import RVIsolation
#endif

/// An rv image left mounted over a project by a host that died mid-start,
/// with no host and no session record, is loud everywhere it can be seen.
@Suite("Stranded mount over a project")
struct StrandedMountSurfaceTests {
    @Test func boxListShowsEachHiddenFolderWithItsFix() throws {
        let stranded = [
            StrandedBoxMount(folder: "/Users/chris/code/rv", device: "/dev/disk20s2", restoresOnStart: false),
            StrandedBoxMount(folder: "/Users/chris/code/app", device: "/dev/disk7s2", restoresOnStart: true),
        ]
        let rows = BoxRows.rows([], stranded: stranded, now: Date())
        #expect(BoxListView(rows: rows, home: "/Users/chris").text() == """
            ◆ rv box list · nothing running · 2 need you

              ✕ ~/code/app    your files are hidden behind a dead box
              ✕ ~/code/rv     your files are hidden behind a dead box

              > rv box close ~/code/app   puts your files back
              > rv claude                 starts a box in this folder

            """)
        let json = try RobotJSON.encode(
            BoxListRender.document([], stranded: [stranded[0]]), options: .compactISO8601)
        #expect(json.contains(#""stranded_mounts":[{"device":"\/dev\/disk20s2","folder":"\/Users\/chris\/code\/rv","restores_on_start":false}]"#)
            || json.contains(#""stranded_mounts":[{"device":"/dev/disk20s2","folder":"/Users/chris/code/rv","restores_on_start":false}]"#))
        #expect(try RobotJSON.encode(BoxListRender.document([]), options: .compactISO8601)
            == #"{"boxes":[],"schema":"rv.boxes.v1"}"#)
    }

    @Test func aHiddenFolderComesFirstAndCounts() {
        let box = BoxListing(project: "/Users/chris/code/site", workspace: UUID(), state: .open, lastActive: Date())
        let stranded = [StrandedBoxMount(folder: "/Users/chris/code/rv", device: "/dev/disk20s2", restoresOnStart: false)]
        let rows = BoxRows.rows([box], stranded: stranded, now: Date())
        #expect(rows.map(\.id) == ["/Users/chris/code/rv", "/Users/chris/code/site"])
        #expect(BoxRows.summary(rows, now: Date(), memory: true) == "1 working · 1 needs you")
    }

    #if os(macOS)
    private static let image = AttachedWorkspaceImage(
        imagePath: "/Users/chris/.config/rv/boxes/rv-inode-3C39187FCE56.sparseimage",
        device: "/dev/disk20s2", mountPoint: "/Users/chris/code/rv")

    @Test func statusWithNoHostFlagsTheMountAndExitsOne() {
        let report = WorkspaceCommandRun.statusReport(
            .absent, strandedMount: StrandedProjectMount(image: Self.image, restoresOnStart: false)
        ) { _ in .connectFailed(.timedOut) }
        #expect(report.exitCode == 1)
        #expect(report.text.hasPrefix("stranded mount: an rv workspace image is mounted over this project"))
        #expect(report.text.contains("rv-inode-3C39187FCE56.sparseimage"))
        #expect(report.text.contains("'hdiutil detach /dev/disk20s2'"))

        let claimed = WorkspaceCommandRun.statusReport(
            .absent, strandedMount: StrandedProjectMount(image: Self.image, restoresOnStart: true)
        ) { _ in .connectFailed(.timedOut) }
        #expect(claimed.exitCode == 1)
        #expect(claimed.text.contains("run 'rv workspace start' to detach it and put the project back"))
    }

    @Test func statusWithoutAStrandedMountIsUnchanged() {
        let plain = WorkspaceCommandRun.statusReport(.absent, strandedMount: nil) { _ in .connectFailed(.timedOut) }
        #expect(plain == WorkspaceCommandRun.statusReport(.absent) { _ in .connectFailed(.timedOut) })
        #expect(plain.exitCode == 0)
    }

    @Test func refusedStartSaysWhy() {
        let text = WorkspaceCommandRun.ensureFailureText(.strandedMount(Self.image), hostTrustReason: nil)
        #expect(text.hasPrefix("stranded mount:"))
        #expect(text.contains("hdiutil detach /dev/disk20s2"))
    }
    #endif
}
