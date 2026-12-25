#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@testable import RVIsolation

/// Claude's login in boxes, seen from the host. rv never opens a login or a
/// disk with one on it: the disks here cannot be opened (mode 0), or would
/// block whoever opened them (a named pipe).
@Suite("Claude's sign-in in boxes")
struct BoxClaudeSignInTests {
    private final class Root {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("rv-signin-\(UUID().uuidString)").path
        lazy var signIn = BoxClaudeSignIn(stateRoot: path, place: .projectDisks)

        deinit { try? FileManager.default.removeItem(atPath: path) }

        func layout(_ project: String) throws -> BoxProjectVMLayout {
            let id = try #require(BoxProjectIdentity.id(forCanonicalProject: project))
            let layout = BoxProjectVMLayout(stateRoot: path, project: id)
            try FileManager.default.createDirectory(atPath: layout.directory, withIntermediateDirectories: true)
            return layout
        }

        /// A project whose box said `signedIn`, with every disk it has.
        func project(_ name: String, signedIn: Bool?) throws -> BoxProjectVMLayout {
            let layout = try layout(name)
            for disk in [layout.projectDisk, layout.homeDisk, layout.buildDisk, layout.loginDisk] {
                #expect(FileManager.default.createFile(atPath: disk, contents: Data("disk".utf8)))
            }
            chmod(layout.loginDisk, 0)
            try say(signedIn, layout)
            return layout
        }

        func say(_ signedIn: Bool?, _ layout: BoxProjectVMLayout) throws {
            var record = BoxVMRecord(seeded: true, image: "img")
            record.claudeSignedIn = signedIn
            try JSONEncoder().encode(record).write(to: URL(fileURLWithPath: layout.stateFile))
        }
    }

    private func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    // MARK: signed in?

    @Test func aProjectIsSignedInOnlyWhenItsBoxSaidSoAndTheDiskIsThere() throws {
        let root = Root()
        #expect(root.signIn.isSignedIn(project: "/work/app") == false)
        let layout = try root.project("/work/app", signedIn: nil)
        #expect(root.signIn.isSignedIn(project: "/work/app") == false)
        try root.say(true, layout)
        #expect(root.signIn.isSignedIn(project: "/work/app"))
        #expect(root.signIn.isSignedIn(project: "/work/other") == false)
        try root.say(false, layout)
        #expect(root.signIn.isSignedIn(project: "/work/app") == false)
        // The disk took the login with it, whatever the box said before.
        try root.say(true, layout)
        #expect(unlink(layout.loginDisk) == 0)
        #expect(root.signIn.isSignedIn(project: "/work/app") == false)
        #expect(symlink("/etc/hosts", layout.loginDisk) == 0)
        #expect(root.signIn.isSignedIn(project: "/work/app") == false)
        try Data("{".utf8).write(to: URL(fileURLWithPath: layout.stateFile))
        #expect(root.signIn.isSignedIn(project: "/work/app") == false)
    }

    /// A record that did not decode would copy the project in again.
    @Test func aRecordFromBeforeTheFieldStillReads() throws {
        let old = #"{"schema":1,"seeded":true,"image":"img","allowedPorts":[],"refusedPorts":[]}"#
        let record = try JSONDecoder().decode(BoxVMRecord.self, from: Data(old.utf8))
        #expect(record.seeded && record.claudeSignedIn == nil)
    }

    // MARK: signing out

    @Test func signingOutAsksEachBoxFirstAndDeletesOnlyItsLoginDisk() throws {
        let root = Root()
        let first = try root.project("/work/app", signedIn: true)
        let second = try root.project("/work/other", signedIn: nil)
        // Not a project's folder.
        try FileManager.default.createDirectory(
            atPath: root.path + "/projects/notes", withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: root.path + "/projects/notes/login.ext4", contents: nil))
        var asked: Set<String> = []
        let ended = try root.signIn.signOut { id in
            let layout = BoxProjectVMLayout(stateRoot: root.path, project: id)
            // A VM keeps a disk that was deleted under it.
            #expect(exists(layout.loginDisk))
            asked.insert(id.rawValue)
            return id == first.project ? .removed : .notRunning
        }.get()
        #expect(ended == .everywhere)
        #expect(asked == [first.project.rawValue, second.project.rawValue])
        for layout in [first, second] {
            #expect(exists(layout.loginDisk) == false)
            #expect([layout.projectDisk, layout.homeDisk, layout.buildDisk, layout.stateFile].allSatisfy(exists))
        }
        #expect(exists(root.path + "/projects/notes/login.ext4"))
        #expect(root.signIn.isSignedIn(project: "/work/app") == false)
        #expect(try root.signIn.signOut { _ in .notRunning }.get() == .nothingThere)
    }

    @Test func aBoxThatDoesNotConfirmIsNamedAndItsDiskStillGoes() throws {
        let root = Root()
        let running = try root.project("/work/app", signedIn: true)
        let other = try root.project("/work/other", signedIn: true)
        func ask(_ id: BoxProjectID) -> BoxClaudeSignIn.Answer { id == running.project ? .unknown : .notRunning }
        #expect(try root.signIn.signOut(ask: ask).get() == .exceptRunning([running.project]))
        #expect(exists(running.loginDisk) == false && exists(other.loginDisk) == false)
        // It still runs with the login: a second try must not call it done.
        #expect(try root.signIn.signOut(ask: ask).get() == .exceptRunning([running.project]))
    }

    @Test func aDiskThatCannotBeDeletedIsAFailureAndTheOthersGo() throws {
        let root = Root()
        let stuck = try root.layout("/work/app")
        try FileManager.default.createDirectory(atPath: stuck.loginDisk, withIntermediateDirectories: true)
        let others = try (0..<3).map { try root.project("/work/\($0)", signedIn: true) }
        guard case .failure(let failure) = root.signIn.signOut(ask: { _ in .notRunning }) else {
            Issue.record("a login that stayed was called gone")
            return
        }
        #expect(failure.path == stuck.loginDisk)
        #expect(others.allSatisfy { exists($0.loginDisk) == false })
    }

    @Test(.timeLimit(.minutes(1))) func nothingIsEverOpened() throws {
        let root = Root()
        let layout = try root.layout("/work/app")
        // Opening one waits for a writer that never comes.
        try #require(mkfifo(layout.loginDisk, 0o600) == 0)
        try root.say(true, layout)
        #expect(root.signIn.isSignedIn(project: "/work/app") == false)
        #expect(try root.signIn.signOut { _ in .notRunning }.get() == .everywhere)
        #expect(exists(layout.loginDisk) == false)

        let shared = BoxClaudeSignIn(stateRoot: root.path, place: .sharedFolder)
        let folder = BoxClaudeLogin.hostFolder(stateRoot: root.path)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try #require(mkfifo("\(folder)/\(BoxClaudeLogin.fileName)", 0o600) == 0)
        #expect(shared.isSignedIn(project: "/work/app") == false)
        #expect(try shared.signOut { _ in .unknown }.get() == .everywhere)
    }

    /// On a Mac the one file is what running boxes read too.
    @Test func aSharedFolderAsksNoBox() throws {
        let root = Root()
        _ = try root.project("/work/app", signedIn: true)
        let shared = BoxClaudeSignIn(stateRoot: root.path, place: .sharedFolder)
        var asked = 0
        let ended = shared.signOut { _ in
            asked += 1
            return .unknown
        }
        #expect(try ended.get() == .nothingThere)
        #expect(asked == 0)
    }

    // MARK: asking a running box

    @Test(arguments: [
        (0, BoxClaudeSignIn.Answer.removed), (69, .notRunning), (125, .unknown), (1, .unknown),
    ])
    func onlyZeroMeansGone(status: Int, answer: BoxClaudeSignIn.Answer) throws {
        let root = Root()
        let layout = try root.layout("/work/app")
        let helper = "\(root.path)/rv-microvm"
        let script = "#!/bin/sh\n[ \"$*\" = \"sign-out --box-id \(layout.project.rawValue)\" ] || exit 0\nexit \(status)\n"
        #expect(FileManager.default.createFile(
            atPath: helper, contents: Data(script.utf8), attributes: [.posixPermissions: 0o755]))
        #expect(root.signIn.askToRemove(layout.project, helper: helper) == answer)
    }

    @Test func withoutAHelperALiveHolderStaysUnknown() throws {
        let root = Root()
        let layout = try root.layout("/work/app")
        #expect(root.signIn.askToRemove(layout.project, helper: nil) == .notRunning)
        func hold(_ pid: Int32) throws {
            let roster = BoxSeatRoster(holderPID: pid, seats: [], restingSince: nil)
            try JSONEncoder().encode(roster).write(to: URL(fileURLWithPath: layout.seatRoster))
        }
        try hold(getpid())
        #expect(root.signIn.askToRemove(layout.project, helper: nil) == .unknown)
        #expect(root.signIn.askToRemove(layout.project, helper: "/nonexistent/rv-microvm") == .unknown)
        // Past every system's highest process number.
        try hold(Int32.max)
        #expect(root.signIn.askToRemove(layout.project, helper: nil) == .notRunning)
    }

    // MARK: the guest's end

    /// The commands the box runs, against a folder of the test's.
    @Test func theGuestCommandsFindAndRemoveTheLogin() throws {
        let root = Root()
        try FileManager.default.createDirectory(atPath: root.path, withIntermediateDirectories: true)
        let login = "\(root.path)/\(BoxClaudeLogin.fileName)"
        func run(_ arguments: [String]) throws -> Int32 {
            let here = arguments.map { $0.replacing(BoxClaudeLogin.guestDirectory, with: root.path) }
            #expect(here.last == login)
            return try #require(BoxTurnHelper.run(here)).status
        }
        #expect(try run(BoxClaudeLogin.checkArguments) == BoxClaudeLogin.absentStatus)
        #expect(FileManager.default.createFile(atPath: login, contents: nil))
        #expect(try run(BoxClaudeLogin.checkArguments) == BoxClaudeLogin.presentStatus)
        #expect(try run(BoxClaudeLogin.removeArguments) == 0)
        #expect(exists(login) == false)
        #expect(try run(BoxClaudeLogin.removeArguments) == 0)
        try FileManager.default.createDirectory(atPath: login, withIntermediateDirectories: true)
        #expect(try run(BoxClaudeLogin.checkArguments) == BoxClaudeLogin.absentStatus)
        #expect(try run(BoxClaudeLogin.removeArguments) != 0)
    }
}
