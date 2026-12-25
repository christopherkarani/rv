import Foundation
import Testing
@testable import RVCLI

/// A relative PATH entry resolves against the project folder, so a planted
/// `claude` there would run outside the box at first sign-in.
@Suite("Login agent sign-in PATH search")
struct LoginAgentSignInPathTests {
    @Test func skipsRelativePathEntries() {
        let searched = LoginAgentSignIn.searchDirectories(path: ".:node_modules/.bin:/usr/bin::bin:/opt/x/")
        #expect(searched == ["/usr/bin", "/opt/x/", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"])
    }

    /// A relative entry can only be told apart by where it resolves, so the
    /// planted gh sits under this process's own folder.
    @Test func aPlantedGhInARelativePathEntryNeverRuns() throws {
        let folder = ".build/rv-planted-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try Data("#!/bin/sh\necho planted-token\n".utf8).write(to: URL(fileURLWithPath: folder + "/gh"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder + "/gh")
        let absolute = FileManager.default.currentDirectoryPath + "/" + folder
        #expect(LoginAcquire.ghAuthToken(variables: ["PATH": absolute]) == Data("planted-token".utf8))
        #expect(LoginAcquire.ghAuthToken(variables: ["PATH": folder]) != Data("planted-token".utf8))
    }
}
