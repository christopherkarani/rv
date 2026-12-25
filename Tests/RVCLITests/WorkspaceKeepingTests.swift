import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import Testing
@testable import RVCLI

/// What rv says about a box that did not end well: a Mac's is a mounted disk
/// image, a Linux box's is a copy in a folder. Both are read on both systems.
@Suite("Words for where a box's work is")
struct WorkspaceKeepingTests {
    private static let kept = "/home/ada/.config/rv/boxes/0f/kept-1"
    private static let reasons: [WorkspaceRecoveryBlock.Reason] = [
        .tornLog, .corrupt, .ambiguousOwnership, .ambiguousSavedTree, .unprovenProcess, .unrelatedMount,
        .publicationConflict, .missingVolume,
    ]

    private static func report() -> WorkspaceAbandonReport {
        var report = WorkspaceAbandonReport(
            workspace: UUID(), originalPath: "/home/ada/app", volumePresent: true, discarded: ["src/a"], discardedCount: 1,
            retained: [], retainedCount: 0, uncomparedCount: 0, truncated: false, retainedImage: kept)
        report.earlierVersions = "/home/ada/.config/rv/boxes/0f/earlier"
        return report
    }

    /// Every sentence rv has for `keeping`.
    private static func words(_ keeping: WorkspaceKeeping) -> [String] {
        let question = keeping.abandonQuestion(folder: "/home/ada/app")
        let stops: [WorkspaceHostStop] = [.stopped(7), .notRunning, .stillRunning(7)]
        return [
            keeping.untouched, keeping.unchanged, keeping.afterDeath, keeping.afterStop, keeping.statusRefused,
            question.reason, question.sheet, WorkspaceCommandRun.lines(report(), keeping),
            WorkspaceCommandRun.statusStaleHostText(pid: 7, keeping),
            WorkspaceCommandRun.abandonFailedText(nil, keeping),
        ]
            + WorkspaceCommandRun.retainedImageLines(kept, keeping)
            + reasons.map { WorkspaceCommandRun.blockedRecoveryText($0, keeping) }
            + stops.map { WorkspaceCommandRun.closeUnreachableText($0, keeping) }
                .map { $0.replacingOccurrences(of: WorkspaceCommandRun.hostNotReachablePreservedText, with: "") }
    }

    @Test func aLinuxBoxIsNeverCalledADiskImage() {
        for text in Self.words(.copy) {
            // Less the names of states, which `rv workspace status` prints too.
            let said = Self.reasons.reduce(text) { $0.replacingOccurrences(of: $1.rawValue, with: "") }.lowercased()
            for word in ["hdiutil", "volume", "disk image", "mount", "saved tree", "manifest", "sparseimage"] {
                #expect(said.contains(word) == false, "\(word): \(text)")
            }
        }
        #expect(WorkspaceKeeping.copy.untouched == "the box's changes are kept and your project is as it was")
        #expect(WorkspaceKeeping.volume.untouched == "volume and saved changes are preserved")
        #expect(WorkspaceKeeping.volume.unchanged == "did not change the volume or saved tree")
        #expect(Self.words(.volume).contains { $0.contains("hdiutil attach -readonly") })
    }

    @Test func bothSayWhenAbandonHelps() {
        for keeping in WorkspaceKeeping.allCases {
            for reason in Self.reasons {
                let text = WorkspaceCommandRun.blockedRecoveryText(reason, keeping)
                let helps = reason == .publicationConflict || reason == .missingVolume
                #expect(text.contains("run 'rv workspace abandon'") == helps || text.contains("or 'rv workspace abandon'") == helps)
                #expect(text.contains("abandon will refuse") == (helps == false))
                #expect(text.contains("rv workspace status"))
            }
        }
    }

    @Test func anAbandonedLinuxBoxNamesItsKeptCopy() {
        let lines = WorkspaceCommandRun.lines(Self.report(), .copy).split(separator: "\n").map(String.init)
        #expect(lines.contains("not-in-project-path src/a"))
        #expect(lines.contains("the agent's work is kept in \(Self.kept)"))
        #expect(lines.contains("remove: rm -r \(Self.kept)"))
        #expect(lines.contains("earlier versions of files you changed since: /home/ada/.config/rv/boxes/0f/earlier"))
        #expect(lines.contains { $0.contains("already gone") } == false)
    }

    /// Stopping a host from before an update keeps its work out of the
    /// project on Linux, so the owner is not sent to `kill`.
    @Test func aStaleLinuxHostIsClosedNotKilled() {
        let copy = WorkspaceCommandRun.statusStaleHostText(pid: 7, .copy)
        #expect(copy.contains("'rv workspace close'") && copy.contains("kill") == false && copy.contains("pid 7"))
        #expect(WorkspaceCommandRun.statusStaleHostText(pid: 7).contains("kill 7"))
    }

    #if os(Linux)
    @Test func leftoversNameEveryCopyAndItsProject() {
        let copies = [
            ProjectCopyLeft(path: Self.kept, project: "/home/ada/app"),
            ProjectCopyLeft(path: "/home/ada/.config/rv/boxes/1f/kept-2", project: nil),
        ]
        let text = WorkspaceCommandRun.leftoverReport(sessions: [], copies: copies)
        #expect(text.contains("copies with a box's work: 2"))
        #expect(text.contains("  \(Self.kept)  from /home/ada/app"))
        #expect(text.contains("kept-2  from a project rv has no record of"))
        #expect(WorkspaceCommandRun.leftoverReport(sessions: [], copies: []).contains("no copies with a box's work"))
    }

    /// Until boxes are open on Linux, each command says so before it looks
    /// at the project or asks for anything.
    @Test(
        .enabled(if: LinuxBoxSupport.isOpen(.workspaceRun) == false),
        arguments: [
            ["workspace", "start"], ["workspace", "status"], ["workspace", "close"], ["workspace", "leftovers"],
            ["workspace", "run", "--", "/bin/true"], ["workspace", "run", "--macvm", "dev", "--", "/bin/true"],
        ])
    func everyCommandIsStillShut(_ arguments: [String]) async throws {
        var command = try RV.parseAsRoot(arguments)
        let refused = await #expect(throws: ValidationError.self) {
            if var asynchronous = command as? AsyncParsableCommand {
                try await asynchronous.run()
            } else {
                try command.run()
            }
        }
        #expect(refused?.message == ContainedRuntimeRefusal.message)
    }
    #endif
}
