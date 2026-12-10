import Foundation
import Testing
@testable import RVCLI

@Suite("Box GitHub pickup")
struct BoxGitHubPickupTests {
    @Test("taken only when rv holds no GitHub login and the user never logged it out")
    func step() {
        #expect(BoxGitHubPickup.step(held: false, declined: false) == .take)
        #expect(BoxGitHubPickup.step(held: true, declined: false) == .nothing)
        #expect(BoxGitHubPickup.step(held: false, declined: true) == .nothing)
    }

    @Test("logout leaves a marker and connect clears it")
    func marker() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rv-gh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(BoxGitHubPickup.isDeclined(configDirectory: directory) == false)
        BoxGitHubPickup.markDeclined(configDirectory: directory)
        #expect(BoxGitHubPickup.isDeclined(configDirectory: directory))
        BoxGitHubPickup.clearDeclined(configDirectory: directory)
        #expect(BoxGitHubPickup.isDeclined(configDirectory: directory) == false)
    }
}
