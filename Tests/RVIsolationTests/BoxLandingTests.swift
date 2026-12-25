#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Synchronization
import Testing
@testable import RVIsolation

/// The box ends when its agent does (19 Dec 2026): its work lands with no
/// question, files that would run on the Mac wait for a yes, and `rv undo`
/// takes the whole landing back. Real folders; a closure stands in for the
/// host's close.
@Suite("A box's work lands when it ends")
struct BoxLandingTests {
    /// Bound to one box, there until released, and a record rv can't look at
    /// counts as held.
    @Test func aHoldKeepsOneBoxUntilReleased() throws {
        let config = FileManager.default.temporaryDirectory.appendingPathComponent("rv-hold-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: config) }
        let hold = BoxLandingHold(configDirectory: config, workspace: UUID())
        #expect(hold.isHeld == false)
        #expect(hold.hold())
        #expect(hold.isHeld)
        #expect(BoxLandingHold(configDirectory: config, workspace: UUID()).isHeld == false)
        hold.release()
        #expect(hold.isHeld == false)
        // A name too long to look up stands in for any other failure.
        let odd = config.appendingPathComponent(String(repeating: "x", count: 300), isDirectory: true)
        #expect(BoxLandingHold(configDirectory: odd, workspace: UUID()).isHeld)
        #expect(BoxLandingHold(configDirectory: odd, workspace: UUID()).hold() == false)
    }

    final class World: Sendable {
        let root: URL
        let start: Date
        let snapshot: BoxSnapshot
        private let closes = Mutex(0)
        var closed: Int { closes.withLock { $0 } }
        var saved: String { root.appendingPathComponent("code/.rv-saved-0123456789ab").path }
        var box: String { root.appendingPathComponent("code/app").path }
        var config: URL { root.appendingPathComponent("config", isDirectory: true) }

        init(original: [String: String], agent: [String: String?]) throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("rv-box-landing-\(UUID().uuidString)", isDirectory: true)
            let saved = root.appendingPathComponent("code/.rv-saved-0123456789ab").path
            let box = root.appendingPathComponent("code/app").path
            for directory in [saved, box] {
                try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
                for (path, text) in original { try Self.put(text, at: directory + "/" + path) }
            }
            var stamps: [String: BoxInodeStamp] = [:]
            for relative in FileManager.default.subpaths(atPath: saved) ?? [] {
                var info = stat()
                guard lstat(saved + "/" + relative, &info) == 0 else { continue }
                let kind: BoxInodeStamp.Kind = info.st_mode & S_IFMT == S_IFDIR ? .directory : .regular
                stamps[relative] = BoxInodeStamp(
                    device: UInt64(info.st_dev), inode: UInt64(info.st_ino), links: UInt64(info.st_nlink), kind: kind)
            }
            snapshot = BoxSnapshot(stamps: stamps)
            Thread.sleep(forTimeInterval: 0.05)
            start = Date()
            Thread.sleep(forTimeInterval: 0.05)
            for (path, text) in agent { try Self.put(text, at: box + "/" + path) }
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        static func put(_ text: String?, at path: String) throws {
            guard let text else {
                try FileManager.default.removeItem(atPath: path)
                return
            }
            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        }

        func read(_ relative: String) -> String? {
            FileManager.default.contents(atPath: box + "/" + relative).map { String(decoding: $0, as: UTF8.self) }
        }

        var log: BoxLandingLog { BoxLandingLog(configDirectory: config) }
        var trash: BoxTrash { BoxTrash(configDirectory: config) }

        func machine(running: Int = 0, late: Int = 0, letIn: Set<String> = []) -> BoxLandingMachine {
            var savedInfo = stat()
            var boxInfo = stat()
            lstat(saved, &savedInfo)
            stat(box, &boxInfo)
            let source = BoxHomecomingSource(
                project: box, savedRoot: saved, startedAt: start,
                saved: (UInt64(savedInfo.st_dev), UInt64(savedInfo.st_ino)),
                volumeDevice: UInt64(boxInfo.st_dev), snapshot: snapshot)
            let looks = Mutex(0)
            return BoxLandingMachine(
                source: source, boxRoot: box, trash: trash, log: log, agent: "codex", by: .you, now: Date.init,
                stillRunning: { looks.withLock { $0 += 1; return $0 > 1 ? late : running } }, letIn: { holds in Set(holds.map(\.relative)).intersection(letIn) },
                close: { [self] in
                    closes.withLock { $0 += 1 }
                    return nil
                })
        }
    }

    @Test("everything the agent changed lands, with no question, and the box closes")
    func landsEverything() throws {
        let world = try World(original: ["a.txt": "one\n", "gone.txt": "bye\n"], agent: [
            "a.txt": "two\nthree\n", "b.txt": "new\n", "gone.txt": nil,
        ])
        let outcome = BoxLanding.run(world.machine())
        guard case .landed(let record, _) = outcome else {
            Issue.record("expected a landing, got \(outcome)")
            return
        }
        #expect(world.closed == 1)
        #expect(record.files == 3)
        #expect(record.agent == "codex" && record.by == .you && record.seen)
        #expect(record.undo != nil)
        #expect(world.read("a.txt") == "two\nthree\n" && world.read("b.txt") == "new\n" && world.read("gone.txt") == nil)
        #expect(world.log.records() == [record])
    }

    @Test("nothing lands while another agent still works in the box")
    func stillRunning() throws {
        let world = try World(original: ["a.txt": "one\n"], agent: ["a.txt": "two\n"])
        #expect(BoxLanding.run(world.machine(running: 1)) == .stillRunning(1, trash: nil))
        #expect(world.closed == 0)
        #expect(world.log.records().isEmpty)
    }

    @Test("an agent that starts while a box lands: the outcome says where the held files went")
    func startedLate() throws {
        let world = try World(original: ["a.txt": "one\n", ".envrc": "old\n"], agent: [".envrc": "export X=1\n"])
        guard case .stillRunning(1, let trash?) = BoxLanding.run(world.machine(late: 1)) else {
            Issue.record("expected the late agent and the trash entry")
            return
        }
        #expect(world.closed == 0)
        #expect(world.read(".envrc") == "old\n")
        #expect(try String(contentsOfFile: trash.path + "/" + BoxTrash.copiesFolder + "/.envrc", encoding: .utf8) == "export X=1\n")
    }

    @Test("a file that would run on the Mac is held unless let in")
    func holdsRunOnMacFiles() throws {
        let world = try World(original: ["a.txt": "one\n"], agent: ["a.txt": "two\n", ".envrc": "export X=1\n"])
        let outcome = BoxLanding.run(world.machine())
        guard case .landed(let record, _) = outcome else {
            Issue.record("expected a landing, got \(outcome)")
            return
        }
        #expect(record.held == [".envrc"])
        #expect(record.heldIn != nil)
        #expect(world.read(".envrc") == nil)
        #expect(world.read("a.txt") == "two\n")

        let again = try World(original: ["a.txt": "one\n"], agent: [".envrc": "export X=1\n"])
        guard case .landed(let letIn, _) = BoxLanding.run(again.machine(letIn: [".envrc"])) else {
            Issue.record("expected a landing")
            return
        }
        #expect(letIn.held.isEmpty)
        #expect(again.read(".envrc") == "export X=1\n")
    }

    @Test("rv undo puts the project back as it was before the landing")
    func undoTakesItBack() throws {
        let world = try World(original: ["a.txt": "one\n", "gone.txt": "bye\n"], agent: [
            "a.txt": "two\n", "new/b.txt": "new\n", "gone.txt": nil,
        ])
        let outcome = BoxLanding.run(world.machine())
        guard case .landed(let record, _) = outcome else {
            Issue.record("expected a landing, got \(outcome)")
            return
        }
        #expect(BoxLandingUndo.files(record) == ["a.txt", "gone.txt", "new/b.txt"])
        guard case .undone(let files, let trash) = BoxLandingUndo.undo(record, trash: world.trash, log: world.log, now: Date())
        else {
            Issue.record("expected the landing undone")
            return
        }
        #expect(files == 3)
        #expect(trash != nil)
        #expect(world.read("a.txt") == "one\n" && world.read("gone.txt") == "bye\n" && world.read("new/b.txt") == nil)
        #expect(FileManager.default.fileExists(atPath: world.box + "/new") == false)
        #expect(world.log.records().first?.undone == true)
        #expect(world.log.latest(in: world.box, now: Date()) == nil)
    }

    @Test("rv undo keeps what it replaces: the landed version, your edits since included, is in the trash")
    func undoKeepsWhatItReplaces() throws {
        let world = try World(original: ["a.txt": "one\n", "b.txt": "b\n"], agent: ["a.txt": "two\n", "b.txt": "box\n"])
        guard case .landed(let record, _) = BoxLanding.run(world.machine()) else {
            Issue.record("expected a landing")
            return
        }
        try World.put("two\nand an hour of mine\n", at: world.box + "/a.txt")
        guard case .undone(_, let trash) = BoxLandingUndo.undo(record, trash: world.trash, log: world.log, now: Date())
        else {
            Issue.record("expected the landing undone")
            return
        }
        #expect(world.read("a.txt") == "one\n" && world.read("b.txt") == "b\n")
        let kept = try #require(trash).path + "/" + BoxTrash.copiesFolder
        #expect(try String(contentsOfFile: kept + "/a.txt", encoding: .utf8) == "two\nand an hour of mine\n")
        #expect(try String(contentsOfFile: kept + "/b.txt", encoding: .utf8) == "box\n")
    }

    @Test("rv undo replaces nothing it could not keep")
    func undoStopsWhenTheTrashFails() throws {
        let world = try World(original: ["a.txt": "one\n"], agent: ["a.txt": "two\n"])
        guard case .landed(let record, _) = BoxLanding.run(world.machine()) else {
            Issue.record("expected a landing")
            return
        }
        // A trash that can't be made: its root is a file.
        let blocked = world.root.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        #expect(BoxLandingUndo.undo(record, trash: BoxTrash(root: blocked), log: world.log, now: Date())
            == .failed(path: "a.txt"))
        #expect(world.read("a.txt") == "two\n")
    }

    @Test("a box whose work never left its VM lands without the mark that would drop it at the next start")
    func aFailedExportLeavesNoLandedMark() throws {
        let world = try World(original: ["a.txt": "one\n"], agent: [:])
        let layout = try #require(BoxVMHomecoming.layout(configDirectory: world.config, workspace: world.box))
        try FileManager.default.createDirectory(atPath: layout.homecoming, withIntermediateDirectories: true)
        _ = FileManager.default.createFile(atPath: layout.homecomingArchive, contents: Data(repeating: 7, count: 700))
        #expect(BoxVMHomecoming.bringHome(layout: layout, boxRoot: world.box)?.contains("could not") == true)
        guard case .landed = BoxLanding.run(world.machine()) else {
            Issue.record("expected a landing")
            return
        }
        #expect(FileManager.default.fileExists(atPath: layout.homecomingLanded) == false)
    }

    @Test("a landing takes an archive nobody brought home yet, and holds what it must")
    func landsAnArchiveStillWaiting() throws {
        let world = try World(original: ["a.txt": "one\n"], agent: [:])
        let layout = try #require(BoxVMHomecoming.layout(configDirectory: world.config, workspace: world.box))
        try FileManager.default.createDirectory(atPath: layout.homecoming, withIntermediateDirectories: true)
        BoxVMHomecoming.recordFirstCopy(layout: layout, boxRoot: world.box)
        let guest = world.root.appendingPathComponent("guest")
        try BoxReviewFixesTests.put(guest, "a.txt", "from the VM\n")
        try BoxReviewFixesTests.put(guest, ".envrc", "export X=1\n")
        try FileManager.default.moveItem(
            at: try BoxReviewFixesTests.guestTar(guest), to: URL(fileURLWithPath: layout.homecomingArchive))
        guard case .landed(let record, _) = BoxLanding.run(world.machine()) else {
            Issue.record("expected a landing")
            return
        }
        #expect(record.files == 1 && record.undo != nil)
        #expect(record.held == [".envrc"])
        #expect(world.read("a.txt") == "from the VM\n" && world.read(".envrc") == nil)
    }

    @Test("landings written while others are marked are all kept")
    func logWritersDoNotOverwriteEachOther() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rv-landing-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = BoxLandingLog(configDirectory: directory)
        DispatchQueue.concurrentPerform(iterations: 60) { index in
            if index.isMultiple(of: 2) {
                log.append(BoxLandingRecord(
                    project: "/p\(index)", agent: nil, startedAt: Date(), landedAt: Date(), files: 1, linesAdded: 0,
                    linesRemoved: 0, by: .rv, undo: "/t\(index)", held: [], heldIn: nil, yours: [], seen: false))
            } else {
                log.markSeen(log.records())
            }
        }
        #expect(Set(log.records().map(\.project)) == Set((0..<60).filter { $0.isMultiple(of: 2) }.map { "/p\($0)" }))
    }

    @Test("files that run code on the Mac, and when")
    func runOnMac() {
        #expect(BoxRunOnMac.when(".git/hooks/pre-commit") { nil } == "at every commit")
        #expect(BoxRunOnMac.when(".git/hooks/pre-push") { nil } == "at every push")
        #expect(BoxRunOnMac.when(".git/hooks/pre-commit.sample") { nil } == nil)
        #expect(BoxRunOnMac.when(".git/config") { "[core]\n\tbare = false\n" } == nil)
        #expect(BoxRunOnMac.when(".git/config") { "[core]\n\thooksPath = x\n" } != nil)
        #expect(BoxRunOnMac.when(".envrc") { nil } != nil)
        #expect(BoxRunOnMac.when("sub/.envrc") { nil } != nil)
        #expect(BoxRunOnMac.when(".claude/settings.json") { nil } != nil)
        #expect(BoxRunOnMac.when(".rv/review.md") { nil } == "as rv's review rules")
        #expect(BoxRunOnMac.when("src/main.swift") { nil } == nil)
    }

    @Test("a Mac's disk ignores case, so the names are held in any", arguments: [
        ".ENVRC", "sub/.Envrc", ".claude/Settings.json", ".Claude/settings.local.json", ".HUSKY/pre-push",
        ".Git/hooks/pre-commit", ".git/HOOKS/pre-commit", ".MCP.json", ".VSCode/tasks.json", ".hu\u{17F}ky/pre-commit",
        ".git\u{200C}/hooks/pre-commit",
    ])
    func runOnMacInAnyCase(_ path: String) {
        #expect(BoxRunOnMac.when(path) { nil } != nil)
    }

    @Test("other places the Mac runs a file from", arguments: [
        ".git/modules/lib/hooks/post-checkout", ".git/modules/a/b/hooks/pre-commit", "vendor/x/.git/hooks/post-merge",
        "packages/app/.claude/settings.json", ".claude/hooks/check.sh", "sub/.mcp.json", ".cursor/hooks.json",
        "lefthook-local.yml", "lefthook.toml", ".lefthook/pre-commit/check.sh",
        ".git/commondir", "sub/.git/commondir", ".git/modules/lib/commondir", ".git/worktrees/w/commondir",
    ])
    func runOnMacElsewhere(_ path: String) {
        #expect(BoxRunOnMac.when(path) { nil } != nil)
    }

    @Test("a worktree's own folder: its link back lands, its config is read like any other")
    func worktreeFolders() {
        #expect(BoxRunOnMac.when(".git/worktrees/w/commondir") { "../..\n" } == nil)
        #expect(BoxRunOnMac.when(".git/worktrees/w/commondir") { "../../../tools/data\n" } != nil)
        #expect(BoxRunOnMac.when(".git/commondir") { "../..\n" } != nil)
        #expect(BoxRunOnMac.when(".git/worktrees/w/config.worktree") { "[core]\n\thooksPath = ../x\n" } != nil)
        #expect(BoxRunOnMac.when(".git/worktrees/w/HEAD") { "ref: refs/heads/x\n" } == nil)
        #expect(BoxRunOnMac.when(".git/refs/heads/commondir") { "0123\n" } == nil)
    }

    @Test("hook paths under ~ and in included config files count")
    func hookPathsAnywhereInTheConfig() {
        #expect(BoxRunOnMac.runs(
            gitConfig: "[core]\n\thooksPath = ~/app/.githooks\n", project: "/Users/me/app", home: "/Users/me")
            == [".githooks"])
        let files = ["conf/git.cfg": "[core]\n\thooksPath = scripts/hooks\n[include]\n\tpath = git.cfg\n"]
        let runs = BoxRunOnMac.runs(
            gitConfig: "[include]\n\tpath = ../conf/git.cfg\n", project: "/Users/me/app", home: nil, read: { files[$0] })
        #expect(Set(runs) == ["conf/git.cfg", "scripts/hooks"])
    }

    @Test("a git config is held unless every new setting is a plain one", arguments: [
        "[include]\n\tpath = ../x.cfg\n", "[includeIf \"gitdir:~/\"]\n\tpath = x\n", "[diff]\n\texternal = ./x\n",
        "[diff \"p\"]\n\tcommand = ./x\n", "[merge \"m\"]\n\tdriver = ./x %A\n", "[core]\n\tgitProxy = ./x\n",
        "[alias]\n\tst = \"!./x\"\n", "[core] fsmonitor = ./x\n", "[core]\n\thooksPath \\\n = x\n",
        "[core]\n\tworktree = /Users/me\n", "[remote \"origin\"]\n\turl = ext::sh -c ./x\n",
        "[remote \"origin\"]\n\tuploadpack = ./x\n", "[core \"fsmonitor\n", "[credential \"https://github.com\"]\n\thelper = ./x\n",
        "[core.x]\n\tbare = true\n", "\u{FEFF}[core]\n\tfsmonitor = ./x\n",
    ])
    func riskyGitConfig(_ text: String) {
        #expect(BoxRunOnMac.when(".git/config") { text } != nil)
        #expect(BoxRunOnMac.when(".git/config.worktree") { text } != nil)
        #expect(BoxRunOnMac.when(".git/modules/lib/config") { text } != nil)
        #expect(BoxRunOnMac.when("vendor/lib/.git/config") { text } != nil)
    }

    @Test("what git, clones and branches write in a config lands")
    func plainGitConfig() {
        let text = """
            # written by git
            [core]
            \trepositoryformatversion = 0
            \tfilemode = true
            \tbare = false ; a comment
            \tlogAllRefUpdates = true\r
            [remote "origin"]
            \turl = https://github.com/me/app.git
            \tfetch = +refs/heads/*:refs/remotes/origin/*
            [branch "fix/#12 = odd"]
            \tremote = origin
            \tmerge = refs/heads/fix
            [user]
            \tname = "A # B" \\
            C
            \tuseConfigOnly
            [advice]
            \tdetachedHead = false

            """
        #expect(BoxRunOnMac.when(".git/config") { text } == nil)
        #expect(BoxGitConfig.settings(text)?.contains(
            .init(section: "user", name: nil, key: "name", value: "A # B C")) == true)
        #expect(BoxRunOnMac.when(".git/config") { "" } == nil)
        #expect(BoxRunOnMac.when(".git/config") { nil } != nil)
        #expect(BoxRunOnMac.when("docs/config") { "[core]\n\tfsmonitor = x\n" } == nil)
    }

    @Test("settings your own config already has are not asked about again")
    func onlyNewSettingsCount() {
        let mine = "[credential]\n\thelper = osxkeychain\n"
        #expect(BoxRunOnMac.when(".git/config", before: mine) { mine + "[branch \"x\"]\n\tremote = origin\n" } == nil)
        #expect(BoxRunOnMac.when(".git/config", before: mine) { "[credential]\n\thelper = ./x\n" } != nil)
    }

    @Test("a .git file may only name a submodule's own git folder")
    func gitFiles() {
        #expect(BoxRunOnMac.when("lib/.git") { "gitdir: ../.git/modules/lib\n" } == nil)
        #expect(BoxRunOnMac.when("lib/.git") { "gitdir: ../tools/git\n" } != nil)
        #expect(BoxRunOnMac.when("lib/.git") { "gitdir: ../.git/modules/../../tools\n" } != nil)
        #expect(BoxRunOnMac.when(".git") { "gitdir: /tmp/x\n" } != nil)
        #expect(BoxRunOnMac.when(".git") { nil } != nil)
    }

    @Test("a link in place of a held folder is held; one elsewhere lands")
    func links() throws {
        for path in [".husky", ".git/hooks", ".git/modules/lib/hooks", ".Claude", ".vscode", ".git", "sub/.claude", ".rv"] {
            #expect(BoxRunOnMac.when(path, isLink: true) { nil } != nil, "\(path)")
        }
        #expect(BoxRunOnMac.when("docs/latest", isLink: true) { nil } == nil)

        let world = try World(original: ["a.txt": "one\n", "tools/pre-commit": "x\n"], agent: ["a.txt": "two\n"])
        try FileManager.default.createSymbolicLink(atPath: world.box + "/.husky", withDestinationPath: "tools")
        guard case .landed(let record, _) = BoxLanding.run(world.machine()) else {
            Issue.record("expected a landing")
            return
        }
        #expect(record.held == [".husky"])
        #expect(throws: CocoaError.self) {
            try FileManager.default.destinationOfSymbolicLink(atPath: world.box + "/.husky")
        }
        #expect(world.read("a.txt") == "two\n")
    }

    @Test("a script the project's own git config runs is held; its neighbours land")
    func scriptsTheConfigRuns() throws {
        let config = """
            [core]
            \thooksPath = .GitHooks
            [filter "x"]
            \tclean = sh ./tools/clean.sh %f
            [include]
            \tpath = ../.gitconfig
            [alias]
            \tt = "!make test"

            """
        let world = try World(original: [".git/config": config, ".githooks/pre-commit": "ok\n"], agent: [
            ".githooks/pre-commit": "agent\n", "tools/clean.sh": "agent\n", ".gitconfig": "[core]\n\tfsmonitor = x\n",
            "tools/other.sh": "fine\n", "test/a.txt": "fine\n",
        ])
        guard case .landed(let record, _) = BoxLanding.run(world.machine()) else {
            Issue.record("expected a landing")
            return
        }
        #expect(record.held == [".gitconfig", ".githooks/pre-commit", "tools/clean.sh"])
        #expect(world.read(".githooks/pre-commit") == "ok\n")
        #expect(world.read("tools/other.sh") == "fine\n" && world.read("test/a.txt") == "fine\n")
    }

    /// The hold compares your files with the box's. Reading either side from
    /// the other's folder would let every one of these land.
    @Test("a git config the agent changed is compared with yours, and held")
    func heldConfigIsReadFromTheBox() throws {
        let mine = "[core]\n\tbare = false\n"
        let world = try World(original: [".git/config": mine], agent: [".git/config": mine + "\thooksPath = tools\n"])
        guard case .landed(let record, _) = BoxLanding.run(world.machine()) else {
            Issue.record("expected a landing")
            return
        }
        #expect(record.held == [".git/config"])
        #expect(world.read(".git/config") == mine)
    }

    @Test("what your config runs is read from your files, whatever the agent wrote in its copy")
    func runsAreReadFromYours() throws {
        let hidden = "[core]\n\tbare = false\n"
        // The agent takes the setting out of its config and edits the script.
        let direct = try World(
            original: [".git/config": hidden + "\thooksPath = .githooks\n", ".githooks/pre-commit": "ok\n"],
            agent: [".git/config": hidden, ".githooks/pre-commit": "agent\n"])
        guard case .landed(let first, _) = BoxLanding.run(direct.machine()) else {
            Issue.record("expected a landing")
            return
        }
        #expect(first.held == [".githooks/pre-commit"])
        #expect(direct.read(".githooks/pre-commit") == "ok\n")

        // The same through a file your config includes.
        let included = try World(
            original: [
                ".git/config": "[include]\n\tpath = ../.gitconfig\n",
                ".gitconfig": "[core]\n\thooksPath = .githooks\n", ".githooks/pre-commit": "ok\n",
            ],
            agent: [".gitconfig": hidden, ".githooks/pre-commit": "agent\n"])
        guard case .landed(let second, _) = BoxLanding.run(included.machine()) else {
            Issue.record("expected a landing")
            return
        }
        #expect(second.held == [".gitconfig", ".githooks/pre-commit"])
        #expect(included.read(".githooks/pre-commit") == "ok\n")
    }

    @Test("a hooks folder your config names by its full path is the project's own")
    func fullPathHooksFolder() throws {
        let world = try World(original: [".githooks/pre-commit": "ok\n"], agent: [".githooks/pre-commit": "agent\n"])
        let config = "[core]\n\thooksPath = \(world.box)/.githooks\n"
        for side in [world.saved, world.box] { try World.put(config, at: side + "/.git/config") }
        guard case .landed(let record, _) = BoxLanding.run(world.machine()) else {
            Issue.record("expected a landing")
            return
        }
        #expect(record.held == [".githooks/pre-commit"])
        #expect(world.read(".githooks/pre-commit") == "ok\n")
    }

    @Test("a folder the box removed comes back from rv undo as an ordinary one")
    func undoMakesOrdinaryFolders() throws {
        let world = try World(original: ["a.txt": "one\n", "sub/b.txt": "two\n"], agent: [:])
        try FileManager.default.removeItem(atPath: world.box + "/sub")
        guard case .landed(let record, _) = BoxLanding.run(world.machine()) else {
            Issue.record("expected a landing")
            return
        }
        guard case .undone = BoxLandingUndo.undo(record, trash: world.trash, log: world.log, now: Date()) else {
            Issue.record("expected an undo")
            return
        }
        #expect(world.read("sub/b.txt") == "two\n")
        var info = stat()
        #expect(lstat(world.box + "/sub", &info) == 0 && info.st_mode & 0o777 == 0o755)
    }

    @Test("bare rv hears once about what rv ended on its own; a landing clears a stuck note")
    func logSeenAndStuck() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rv-landing-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = BoxLandingLog(configDirectory: directory)
        var stuck = BoxLandingRecord(
            project: "/p", agent: nil, startedAt: Date(), landedAt: Date(), files: 0, linesAdded: 0, linesRemoved: 0,
            by: .rv, undo: nil, held: [], heldIn: nil, yours: [], seen: false)
        stuck.stuck = "a.txt was replaced outside the box"
        log.append(stuck)
        let away = BoxLandingRecord(
            project: "/p", agent: "claude", startedAt: Date(), landedAt: Date(), files: 7, linesAdded: 1,
            linesRemoved: 0, by: .rv, undo: "/t", held: [], heldIn: nil, yours: [], seen: false)
        log.append(away)
        #expect(log.records() == [away])
        #expect(log.unseen(now: Date()) == [away])
        log.markSeen([away])
        #expect(log.unseen(now: Date()).isEmpty)
        #expect(log.latest(in: "/p", now: Date())?.agent == "claude")
    }

    @Test("a run note whose process is gone is skipped and removed")
    func runNotes() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rv-run-notes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let notes = BoxRunNotes(configDirectory: directory)
        notes.write(BoxRunNote(project: "/p", agent: "claude", pid: getpid(), tty: "ttys004", startedAt: Date()))
        // A pid far past any live one.
        notes.write(BoxRunNote(project: "/p", agent: "codex", pid: 4_000_000, tty: nil, startedAt: Date()))
        #expect(notes.live(in: "/p").map(\.agent) == ["claude"])
        #expect(FileManager.default.fileExists(atPath: notes.directory.appendingPathComponent("4000000.json").path) == false)
        notes.remove(pid: getpid())
        #expect(notes.live().isEmpty)
    }

    @Test("Codex's exit lines become the receipt's tokens and a boxed resume")
    func codexExitLines() {
        var hint = ClaudeResumeHint()
        let out = hint.pass(Data("bye\nToken usage: total=46,612 input=40,000 output=6,612\nTo continue this session, run codex resume 01a28ba6-1111-2222-3333-444455556666\n".utf8))
            + hint.drain()
        #expect(String(decoding: out, as: UTF8.self) == "bye\n")
        #expect(hint.tokens == 46_612)
        #expect(hint.codexSessionID == "01a28ba6-1111-2222-3333-444455556666")

        var twoLines = ClaudeResumeHint()
        let shown = twoLines.pass(Data("To continue this session, run:\n  codex resume 01A28BA6-1111-2222-3333-444455556666\n".utf8))
            + twoLines.drain()
        #expect(shown.isEmpty)
        #expect(twoLines.codexSessionID == "01a28ba6-1111-2222-3333-444455556666")
    }
}
