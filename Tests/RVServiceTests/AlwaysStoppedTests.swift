import Foundation
import RVDomain
import RVPolicy
import Testing
@testable import RVService

/// Chris, 22 Dec 2026: "Always stopped, even with Files, Git and Disks off".
@Suite("always stopped", .timeLimit(.minutes(4)))
struct AlwaysStoppedTests {
    /// A home whose owner turned off every pack that is on from the start.
    static func allOff() throws -> LeanStopsTests.Place {
        let place = try LeanStopsTests.place()
        try "[packs]\ndisabled = [\"core.filesystem\", \"system.disk\", \"core.git\"]\n".write(
            to: PacksConfigStore.configURL(home: place.lean), atomically: true, encoding: .utf8)
        return place
    }

    @Test(arguments: [
        "rm -rf ~", "rm -rf ~/", "rm -rf $HOME", "rm -rf /", "sudo rm -rf /*", "echo hi && rm -rf ~/", "bash -c 'rm -rf $HOME'",
        "diskutil eraseDisk JHFS+ X /dev/disk2", "dd if=/dev/zero of=/dev/sda", "mkfs.ext4 /dev/sda1",
        "git reset --hard; rm -rf ~",
    ])
    func wipesStop_withFilesGitAndDisksOff(_ command: String) async throws {
        let place = try Self.allOff()
        defer { LeanStopsTests.remove(place) }
        #expect(await RuleExceptionScopeTests.decision(command, place: place) != .allow, "\(command)")
    }

    /// The floor is only the floor: what the owner turned off runs.
    @Test(arguments: ["git reset --hard", "git push --force origin main", "rm -rf ~/Documents", "ls", "echo 'rm -rf ~'"])
    func theRestRuns_asTheOwnerAsked(_ command: String) async throws {
        let place = try Self.allOff()
        defer { LeanStopsTests.remove(place) }
        #expect(await RuleExceptionScopeTests.decision(command, place: place) == .allow, "\(command)")
    }
}
