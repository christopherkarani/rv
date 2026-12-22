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

    /// Chris, 19 Dec: a tab in ~/rv_test followed the real folder when a
    /// box set it aside, and `rv claude` there refused the saved path.
    @Test func aSetAsideFolderGivesWayToTheShellsPWD() {
        let resolve: (String) -> String? = { $0.hasPrefix("/") ? $0 : nil }
        #expect(BoxRun.workingDirectory(
            current: "/Users/chris/.rv-saved-9FDBD7E53E59", shellPWD: "/Users/chris/rv_test", resolve: resolve)
            == "/Users/chris/rv_test")
        // Standing in the saved folder on purpose: PWD names it too.
        #expect(BoxRun.workingDirectory(
            current: "/Users/chris/.rv-saved-9FDBD7E53E59/src", shellPWD: "/Users/chris/.rv-saved-9FDBD7E53E59/src",
            resolve: resolve) == "/Users/chris/.rv-saved-9FDBD7E53E59/src")
        #expect(BoxRun.workingDirectory(
            current: "/Users/chris/.rv-saved-9FDBD7E53E59", shellPWD: nil, resolve: resolve)
            == "/Users/chris/.rv-saved-9FDBD7E53E59")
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
