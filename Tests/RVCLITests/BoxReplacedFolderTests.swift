import Foundation
import Testing
@testable import RVCLI

/// A shell standing in a box volume that a later start unmounted: its
/// `getcwd` fails for good, but `$PWD` still names the project.
@Suite("rv box finds the folder a shell lost")
struct BoxReplacedFolderTests {
    @Test func aFolderThatResolvesIsUsedAsIs() throws {
        let folder = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let resolved = BoxRun.workingDirectory(current: folder, shellPWD: "/nowhere", resolve: BoxRun.canonical)
        #expect(resolved == BoxRun.canonical(folder))
    }

    @Test func aLostFolderFallsBackToTheShellsPWD() throws {
        let project = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: project) }
        let lost = try Self.makeFolder()
        try FileManager.default.removeItem(atPath: lost)

        let resolved = BoxRun.workingDirectory(current: lost, shellPWD: project, resolve: BoxRun.canonical)
        #expect(resolved == BoxRun.canonical(project))
    }

    @Test(arguments: [nil, "", "relative/path", "/no/such/folder"])
    func withNoUsablePWDTheFolderIsMissing(pwd: String?) {
        #expect(BoxRun.workingDirectory(current: "", shellPWD: pwd, resolve: BoxRun.canonical) == nil)
    }

    private static func makeFolder() throws -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-box-folder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }
}
