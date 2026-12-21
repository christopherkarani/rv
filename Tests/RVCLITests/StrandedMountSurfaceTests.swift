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
    static let utc = TimeZone(identifier: "UTC")!

    @Test func boxListShowsEachHiddenFolderWithItsFix() throws {
        let stranded = [
            StrandedBoxMount(folder: "/Users/chris/code/rv", device: "/dev/disk20s2", restoresOnStart: false),
            StrandedBoxMount(folder: "/Users/chris/code/app", device: "/dev/disk7s2", restoresOnStart: true),
        ]
        #expect(BoxListRender.text([], home: "/Users/chris", timeZone: Self.utc, stranded: stranded) == """
            ◆ rv box list · no boxes
              ✕ ~/code/app   stranded mount · files hidden · rv workspace start --workspace ~/code/app
              ✕ ~/code/rv   stranded mount · files hidden · hdiutil detach /dev/disk20s2

            """)
        let json = try RobotJSON.encode(
            BoxListRender.document([], stranded: [stranded[0]]), options: .compactISO8601)
        #expect(json.contains(#""stranded_mounts":[{"device":"\/dev\/disk20s2","folder":"\/Users\/chris\/code\/rv","restores_on_start":false}]"#)
            || json.contains(#""stranded_mounts":[{"device":"/dev/disk20s2","folder":"/Users/chris/code/rv","restores_on_start":false}]"#))
        #expect(try RobotJSON.encode(BoxListRender.document([]), options: .compactISO8601)
            == #"{"boxes":[],"schema":"rv.boxes.v1"}"#)
    }

    @Test func boxListKeepsBoxesAndAddsHiddenFoldersBelow() {
        let box = BoxListing(project: "/Users/chris/code/site", workspace: UUID(), state: .open,
                             lastActive: Date(timeIntervalSince1970: 1_763_769_600))
        let stranded = [StrandedBoxMount(folder: "/Users/chris/code/rv", device: "/dev/disk20s2", restoresOnStart: false)]
        let text = BoxListRender.text([box], home: "/Users/chris", timeZone: Self.utc, stranded: stranded)
        #expect(text.hasPrefix(BoxListRender.text([box], home: "/Users/chris", timeZone: Self.utc)))
        #expect(text.hasSuffix("  ✕ ~/code/rv   stranded mount · files hidden · hdiutil detach /dev/disk20s2\n"))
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
