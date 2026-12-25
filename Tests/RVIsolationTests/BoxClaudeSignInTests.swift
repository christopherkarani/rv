#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@testable import RVIsolation

/// Claude's login in boxes, seen from the host. rv never opens a login: the
/// ones here cannot be opened (mode 0), or would block whoever opened them
/// (a named pipe).
@Suite("Claude's sign-in in boxes")
struct BoxClaudeSignInTests {
    private final class Root {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("rv-signin-\(UUID().uuidString)").path
        var signIn: BoxClaudeSignIn { BoxClaudeSignIn(stateRoot: path) }
        var folder: String { BoxClaudeLogin.hostFolder(stateRoot: path) }
        var login: String { folder + "/" + BoxClaudeLogin.fileName }

        func makeFolder() throws {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(atPath: path) }
    }

    private func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    @Test("signed in when Claude left a file, which rv deletes unopened, once for every box")
    func signsOut() throws {
        let root = Root()
        #expect(root.signIn.isSignedIn == false)
        #expect(try root.signIn.signOut().get() == false)
        try root.makeFolder()
        #expect(root.signIn.isSignedIn == false)
        #expect(try root.signIn.signOut().get() == false)
        #expect(FileManager.default.createFile(atPath: root.login, contents: Data("login".utf8)))
        #expect(chmod(root.login, 0) == 0)
        #expect(root.signIn.isSignedIn)
        #expect(try root.signIn.signOut().get())
        #expect(root.signIn.isSignedIn == false && exists(root.login) == false)
        #expect(exists(root.folder))
    }

    @Test("a link or a pipe in the login's place is no login, and what a link leads to stays")
    func oddFiles() throws {
        let root = Root()
        try root.makeFolder()
        let elsewhere = root.path + "/elsewhere"
        #expect(FileManager.default.createFile(atPath: elsewhere, contents: Data()))
        #expect(symlink(elsewhere, root.login) == 0)
        #expect(root.signIn.isSignedIn == false)
        #expect(try root.signIn.signOut().get())
        #expect(exists(elsewhere) && exists(root.login) == false)
        #expect(mkfifo(root.login, 0o600) == 0)
        #expect(root.signIn.isSignedIn == false)
    }

    @Test("a login that cannot be deleted is said, with its path")
    func cannotDelete() throws {
        let root = Root()
        // A folder in its place, which `unlink` takes for nobody.
        try FileManager.default.createDirectory(atPath: root.login, withIntermediateDirectories: true)
        guard case .failure(let failure) = root.signIn.signOut() else {
            Issue.record("deleted a folder")
            return
        }
        #expect(failure.path == root.login && failure.reason.isEmpty == false)
    }
}
