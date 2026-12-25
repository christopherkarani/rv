import Foundation
import Testing
@testable import RVIsolation

/// rv term's control center in a box: the verbs with words (diff, stat,
/// preview, restore, rewind, redo), built only from typed values on the
/// Mac, read back the same way at the holder, and the guest's answers read
/// as untrusted. The last test drives the real guest script with the argv
/// the Mac builds and reads its real output.
@Suite("Box turns (rv term control center)")
struct BoxTurnControlTests {
    // MARK: typed words

    @Test func aTurnNumberIsDigitsOnlyAndInRange() {
        #expect(BoxTurnNumber(word: "1")?.value == 1)
        #expect(BoxTurnNumber(word: "9999")?.value == 9999)
        for word in ["0", "01", "-1", "+1", " 1", "1 ", "1\n", "1x", "", "10000", "١", "1.0", "0x1"] {
            #expect(BoxTurnNumber(word: word) == nil, "\(word.debugDescription)")
        }
        #expect(BoxTurnNumber(0) == nil && BoxTurnNumber(10_000) == nil && BoxTurnNumber(-3) == nil)
        #expect(BoxTurnNumber(42)?.word == "42")
    }

    @Test func aPathStaysInsideTheTree() {
        for good in ["README", "src/a.txt", "a b/c d.txt", "é/ü.swift", ".gitignore", ".github/x", "a..b", "x.git", "*"] {
            #expect(BoxTurnPath(good)?.value == good, "\(good)")
        }
        let bad = [
            "", "/etc/passwd", "../x", "src/../../x", "x/..", "-rf", "--output=/tmp/o", ".", "..", "./src", "src/",
            "src//a", ".git", ".GIT/config", "src/.Git/x", "a\nb", "a\tb", "a\u{1B}[31mb", "a\u{0}b", "a\rb",
            "a\u{7F}b", "a\u{85}b", String(repeating: "x", count: 1025),
        ]
        for raw in bad { #expect(BoxTurnPath(raw) == nil, "\(raw.debugDescription)") }
        #expect(BoxTurnPath(String(repeating: "x", count: 1024)) != nil)
    }

    // MARK: argv

    @Test func theGuestArgvComesFromTypedValuesOnly() throws {
        let three = try #require(BoxTurnNumber(3))
        let path = try #require(BoxTurnPath("src/a.txt"))
        let bin = BoxTurnVerb.guestPath
        #expect(BoxTurnCall.diff(.turn(three)).guestArguments(seat: nil) == [bin, "diff", "turn", "3"])
        #expect(BoxTurnCall.diff(.now, path: path).guestArguments(seat: nil) == [bin, "diff", "now", "src/a.txt"])
        #expect(BoxTurnCall.diff(.all).guestArguments(seat: "codex-1") == [bin, "--seat", "codex-1", "diff", "all"])
        #expect(BoxTurnCall.stat(.turn(three)).guestArguments(seat: nil) == [bin, "stat", "turn", "3"])
        #expect(BoxTurnCall.preview(three).guestArguments(seat: nil) == [bin, "preview", "3"])
        #expect(BoxTurnCall.restore(three, path: path).guestArguments(seat: nil) == [bin, "restore", "3", "src/a.txt"])
        #expect(BoxTurnCall.rewind(three).guestArguments(seat: nil) == [bin, "rewind", "3"])
        #expect(BoxTurnCall.redo.guestArguments(seat: nil) == [bin, "redo"])
        #expect(BoxTurnCall.list.guestArguments(seat: nil) == BoxTurnVerb.list.guestArguments(seat: nil))
        #expect(BoxTurnCall.start.guestArguments(seat: "codex-1") == [bin, "checkpoint", "start"])
        // A seat rv does not make never reaches the guest as itself.
        #expect(BoxTurnCall.redo.guestArguments(seat: "../x") == [bin, "--seat", "invalid", "redo"])
        // A verb with words asked for bare gets none, and the guest refuses it.
        #expect(BoxTurnVerb.restore.guestArguments(seat: nil) == [bin, "restore"])
        #expect(BoxTurnCall(.restore) == nil && BoxTurnCall(.diff) == nil && BoxTurnCall(.redo) == .redo)
    }

    @Test func theHelperArgvEndsItsOptionsBeforeTheWords() throws {
        let id = try #require(BoxProjectIdentity.id(forCanonicalProject: "/Users/ada/app"))
        let call = BoxTurnCall.restore(try #require(BoxTurnNumber(2)), path: try #require(BoxTurnPath("help")))
        #expect(BoxTurns.helperArguments(helper: "/h", id: id, project: "/Users/ada/app", call: call, seat: "codex-1")
            == ["/h", "turn", "--box-id", id.rawValue, "--workspace", "/Users/ada/app", "--seat", "codex-1", "--",
                "restore", "2", "help"])
        // A verb without words is spelled as before, for an older helper.
        #expect(BoxTurns.helperArguments(helper: "/h", id: id, project: "/p", call: .redo)
            == BoxTurns.helperArguments(helper: "/h", id: id, project: "/p", verb: .redo))
    }

    // MARK: the wire

    @Test func wordsTravelAndAreReadBackAsTheirTypes() throws {
        let path: BoxTurnPath = try #require(BoxTurnPath("a b/c"))
        let call = BoxTurnCall.diff(.turn(try #require(BoxTurnNumber(12))), path: path)
        let request = BoxAttachRequest.turn(project: "/p", call: call, seat: "codex-1")
        #expect(request.turn == "diff@codex-1" && request.turnWords == ["turn", "12", "a b/c"])
        let decoded = try JSONDecoder().decode(BoxAttachRequest.self, from: JSONEncoder().encode(request))
        #expect(decoded.turnTarget?.call == call && decoded.turnTarget?.seat == "codex-1")
        #expect(decoded.turnTarget?.verb == .diff)
        // A call without words sends none: the wire is as before.
        #expect(BoxAttachRequest.turn(project: "/p", call: .redo).turnWords == nil)
        #expect(BoxAttachRequest.turn(project: "/p", call: .list) == BoxAttachRequest.turn(project: "/p", verb: .list))
        // An older request (no words key) still reads.
        let old = try JSONDecoder().decode(
            BoxAttachRequest.self, from: JSONEncoder().encode(BoxAttachRequest.turn(project: "/p", verb: .undo)))
        #expect(old.turnTarget?.call == .undo)
    }

    @Test func wordsThatDoNotReadBackMeanNoCall() throws {
        func target(_ verb: String, _ words: [String]?) -> BoxTurnCall? {
            var request = BoxAttachRequest.turn(project: "/p", verb: .list)
            request.turn = verb
            request.turnWords = words
            return request.turnTarget?.call
        }
        let refused: [(String, [String]?)] = [
            ("diff", nil), ("diff", []), ("diff", ["turn"]), ("diff", ["turn", "0"]), ("diff", ["turn", "01"]),
            ("diff", ["turn", "1", "../x"]), ("diff", ["now", "-rf"]), ("diff", ["now", "/etc/passwd"]),
            ("diff", ["now", "a\nb"]), ("diff", ["now", "a", "b"]), ("diff", ["yesterday"]),
            ("stat", ["now", "README"]), ("stat", ["turn", "x"]), ("preview", []), ("preview", ["1", "2"]),
            ("preview", ["-1"]), ("rewind", ["10000"]), ("rewind", ["1 "]), ("restore", ["1"]),
            ("restore", ["1", ".git/config"]), ("restore", ["src/a", "1"]), ("restore", ["1", "a", "b"]),
            ("redo", ["1"]), ("undo", ["now"]), ("list", ["--", "x"]), ("start", []), ("checkpoint", ["start"]),
            ("mark", ["busy"]), ("diff", ["now", "a", "b", "c", "d"]),
        ]
        for (verb, words) in refused {
            #expect(target(verb, words) == nil, "\(verb) \(String(describing: words))")
            #expect(BoxTurnCall.requested(verb, words: words ?? []) == nil || words == nil)
        }
        #expect(target("rewind", ["7"]) == .rewind(try #require(BoxTurnNumber(7))))
        #expect(target("restore", ["1", "src/a"])?.turn?.value == 1)
        #expect(target("stat", ["all"]) == .stat(.all))
        // A request that carries a command is never a turn, words or not.
        var agent = BoxAttachRequest.turn(project: "/p", call: .redo)
        agent.command = ["/bin/sh"]
        #expect(agent.turnTarget == nil)
    }

    // MARK: reading the guest's answers

    @Test func aDiffReadsItsHeaderAndDropsAPartialLastLineWhenCut() {
        #expect(BoxTurns.diff(status: 0, stdout: "diff\tcomplete\n") == BoxTurnDiff(text: "", cut: false))
        #expect(BoxTurns.diff(status: 0, stdout: "diff\tcomplete\n+a\n-b\n") == BoxTurnDiff(text: "+a\n-b\n", cut: false))
        #expect(BoxTurns.diff(status: 0, stdout: "diff\tcut\n+a\n-b") == BoxTurnDiff(text: "+a\n", cut: true))
        #expect(BoxTurns.diff(status: 0, stdout: "diff\tcut\n@@ -1 +1 @@\n-a\r\n+b\r\n+par")
            == BoxTurnDiff(text: "@@ -1 +1 @@\n-a\r\n+b\r\n", cut: true))
        #expect(BoxTurns.diff(status: 0, stdout: "diff\tcut\n+b\r\n") == BoxTurnDiff(text: "+b\r\n", cut: true))
        #expect(BoxTurns.diff(status: 0, stdout: "diff\tcut\n+abc") == BoxTurnDiff(text: "", cut: true))
        #expect(BoxTurns.diff(status: 3, stdout: "nothing\n") == BoxTurnDiff(text: "", cut: false))
        for (status, out) in [
            (Int32(0), ""), (0, "diff\tcomplete"), (0, "diff\tpartial\n+a\n"), (0, "+a\n"), (1, "diff\tcomplete\n"),
            (69, ""), (3, "diff\tcomplete\n"), (125, "nothing\n"),
            (0, "diff\tcomplete\n" + String(repeating: "x", count: 16_384)),
        ] {
            #expect(BoxTurns.diff(status: status, stdout: out) == nil, "\(status) \(out.prefix(40).debugDescription)")
        }
    }

    @Test func aStatListsFilesWithCountsOrBinary() {
        let out = "stat\t3\t2\nfile\t1\t0\tsrc/a.txt\nfile\t-\t-\t\"odd\\nname\"\n"
        #expect(BoxTurns.stat(status: 0, stdout: out) == BoxTurnStat(files: 3, listed: [
            BoxTurnFileStat(name: "src/a.txt", added: 1, removed: 0),
            BoxTurnFileStat(name: "\"odd\\nname\"", added: nil, removed: nil),
        ]))
        #expect(BoxTurns.stat(status: 0, stdout: out)?.cut == true)
        #expect(BoxTurns.stat(status: 0, stdout: "stat\t0\t0\n") == BoxTurnStat(files: 0, listed: []))
        #expect(BoxTurns.stat(status: 3, stdout: "nothing\n") == BoxTurnStat(files: 0, listed: []))
        for out in [
            "", "stat\t1\t1\n", "stat\t1\t2\nfile\t1\t1\ta\nfile\t1\t1\tb\n", "stat\t1\t1\nfile\t1\t-\ta\n",
            "stat\t1\t1\nfile\t-1\t0\ta\n", "stat\t1\t1\nfile\t1\t0\t\n", "stat\t1\t1\nfile\t1\t0\ta\tb\n",
            "stat\t1\t1\nfile\t1\t0\ta\nextra\n", "stat\t1\t1\nfile\t1\t0\ta", "stat\t-1\t0\n", "stats\t0\t0\n",
        ] {
            #expect(BoxTurns.stat(status: 0, stdout: out) == nil, "\(out.debugDescription)")
        }
        #expect(BoxTurns.stat(status: 1, stdout: "stat\t0\t0\n") == nil)
    }

    @Test func aPreviewReadsItsTurnsAndFiles() {
        let out = """
            preview\t3\t2\t1
            turns\t2\t2
            turn\t1\t1700000000\tturn\t1\tsrc/a.txt
            turn\t2\t1699999000\tturn\t3\tREADME, bin.dat, "odd\\nname"
            stat\t2\t2
            file\t0\t1\tREADME
            file\t1\t0\tsrc/scratch.txt

            """
        let preview = BoxTurns.preview(status: 0, stdout: out)
        #expect(preview?.turn == 3 && preview?.turnsBack == 2 && preview?.changedSince == 1)
        #expect(preview?.turns.map(\.number) == [1, 2] && preview?.turns.last?.names.count == 3)
        #expect(preview?.stat.listed.first == BoxTurnFileStat(name: "README", added: 0, removed: 1))
        #expect(BoxTurns.preview(status: 0, stdout: "preview\t1\t0\t0\nturns\t0\t0\nstat\t0\t0\n")?.turns == [])
        for bad in [
            "preview\t3\t1\t0\nturns\t1\t1\nturn\t1\t1\tturn\t1\ta\nstat\t0\t0\n",  // n - 1 is 2
            "preview\t2\t1\t0\nturns\t1\t1\nturn\t2\t1\tturn\t1\ta\nstat\t0\t0\n",  // numbered from 1
            "preview\t2\t1\t0\nturns\t1\t2\nturn\t1\t1\tturn\t1\ta\nstat\t0\t0\n",  // lists more than it has
            "preview\t2\t1\t0\nturns\t1\t1\nturn\t1\t1\tturn\t1\ta\n",  // no stat
            "preview\t0\t-1\t0\nturns\t0\t0\nstat\t0\t0\n", "nothing\n",
        ] {
            #expect(BoxTurns.preview(status: 0, stdout: bad) == nil, "\(bad.debugDescription)")
        }
        #expect(BoxTurns.preview(status: 3, stdout: "nothing\n") == nil)
    }

    @Test func aChangeIsOnlyWhatTheGuestReported() throws {
        let two = try #require(BoxTurnNumber(2))
        let restore = BoxTurnCall.restore(two, path: try #require(BoxTurnPath("README")))
        #expect(BoxTurns.change(call: restore, status: 0, stdout: "aside\t1\nrestored\t2\twritten\n", stderr: "")
            == .restored(turn: 2, removed: false, setAside: 1))
        #expect(BoxTurns.change(call: restore, status: 0, stdout: "restored\t2\tremoved\n", stderr: "")
            == .restored(turn: 2, removed: true, setAside: nil))
        #expect(BoxTurns.change(call: .rewind(two), status: 0, stdout: "rewound\t1\t2\ta, b\n", stderr: "")
            == .rewound(turns: 1, files: 2, names: ["a", "b"], setAside: nil))
        #expect(BoxTurns.change(call: .redo, status: 0, stdout: "aside\t3\nredone\t4\t1\tsrc/a.txt\n", stderr: "")
            == .redone(turns: 4, files: 1, names: ["src/a.txt"], setAside: 3))
        #expect(BoxTurns.change(call: .redo, status: 3, stdout: "nothing\n", stderr: "") == .nothing)
        #expect(BoxTurns.change(call: .rewind(two), status: 69, stdout: "", stderr: "") == .notRunning)
        #expect(BoxTurns.change(call: .redo, status: 1, stdout: "", stderr: "x\nrv-box-turns: two rewinds\n")
            == .failed("rv-box-turns: two rewinds"))
        func failed(_ call: BoxTurnCall, _ status: Int32, _ out: String) -> Bool {
            if case .failed = BoxTurns.change(call: call, status: status, stdout: out, stderr: "") { return true }
            return false
        }
        #expect(failed(restore, 0, ""))
        #expect(failed(restore, 0, "restored\t3\twritten\n"))  // another turn
        #expect(failed(restore, 0, "restored\t2\tmaybe\n"))
        #expect(failed(restore, 0, "rewound\t1\t1\ta\n"))
        #expect(failed(restore, 0, "aside\t1\naside\t1\nrestored\t2\twritten\n"))
        #expect(failed(restore, 0, "aside\t-1\nrestored\t2\twritten\n"))
        #expect(failed(.rewind(two), 0, "rewound\t2\t1\ta\n"))  // rewind 2 drops one turn
        #expect(failed(.rewind(two), 0, "rewound\t1\t1\ta, b\n"))  // more names than files
        #expect(failed(.redo, 0, "redone\t0\t0\t\n"))
        #expect(failed(.redo, 0, "redone\t1\t1\ta\nredone\t1\t1\ta\n"))
        #expect(failed(.diff(.now), 0, "diff\tcomplete\n"))
        #expect(failed(.diff(.now), 3, "nothing\n"))
        #expect(failed(.redo, 125, ""))
    }

    // MARK: the real guest script, through the Mac's argv and parsers

    @Test(.enabled(
        if: ["/usr/bin/git", "/usr/bin/flock"].allSatisfy(FileManager.default.isExecutableFile(atPath:)),
        "needs /usr/bin/git and /usr/bin/flock"))
    func theGuestsRealAnswersReadAsTheMacExpects() throws {
        let here = URL(fileURLWithPath: #filePath)
        let script = here.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Packages/rv-microvm/image/guest-init/rv-box-turns").path
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("rv-turns-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        let tree = work.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: tree.appendingPathComponent("src"), withIntermediateDirectories: true)
        func write(_ name: String, _ text: String) throws {
            try Data(text.utf8).write(to: tree.appendingPathComponent(name))
        }
        func run(_ call: BoxTurnCall) throws -> (status: Int32, stdout: String, stderr: String) {
            var argv = call.guestArguments(seat: nil)
            argv[0] = script
            return try runScript(argv, tree: tree, work: work)
        }
        func checkpoint() throws {
            _ = try runScript([script, "checkpoint", "turn"], tree: tree, work: work)
        }
        try write("src/a.txt", "a\nb\n")
        try write("README", "keep\n")
        _ = try runScript([script, "checkpoint", "start"], tree: tree, work: work)
        try write("src/a.txt", "a\nB\n")
        try checkpoint()
        try FileManager.default.removeItem(at: tree.appendingPathComponent("README"))
        try write("src/new.txt", "new\n")
        try checkpoint()
        try write("src/scratch.txt", "scratch\n")

        let one = try #require(BoxTurnNumber(1))
        let two = try #require(BoxTurnNumber(2))
        let path: BoxTurnPath = try #require(BoxTurnPath("src/a.txt"))
        let ran = try run(.diff(.turn(two), path: path))
        let diff = try #require(BoxTurns.diff(status: ran.status, stdout: ran.stdout))
        #expect(diff.cut == false && diff.text.contains("\n-b\n+B\n") && diff.text.contains("README") == false)
        let stat = try #require(try { let r = try run(.stat(.all)); return BoxTurns.stat(status: r.status, stdout: r.stdout) }())
        #expect(stat.files == 4 && stat.listed.contains(BoxTurnFileStat(name: "README", added: 0, removed: 1)))
        let shown = try run(.preview(two))
        let preview = try #require(BoxTurns.preview(status: shown.status, stdout: shown.stdout))
        #expect(preview.turnsBack == 1 && preview.changedSince == 1 && preview.turns.first?.names == ["README", "src/new.txt"])
        let restored = try run(.restore(one, path: try #require(BoxTurnPath("README"))))
        #expect(BoxTurns.change(call: .restore(one, path: try #require(BoxTurnPath("README"))), status: restored.status,
            stdout: restored.stdout, stderr: restored.stderr) == .restored(turn: 1, removed: false, setAside: 1))
        let rewound = try run(.rewind(two))
        #expect(BoxTurns.change(call: .rewind(two), status: rewound.status, stdout: rewound.stdout, stderr: rewound.stderr)
            == .rewound(turns: 1, files: 2, names: ["README", "src/new.txt"], setAside: 2))
        let redone = try run(.redo)
        #expect(BoxTurns.change(call: .redo, status: redone.status, stdout: redone.stdout, stderr: redone.stderr)
            == .redone(turns: 1, files: 2, names: ["README", "src/new.txt"], setAside: nil))
        let again = try run(.redo)
        #expect(BoxTurns.change(call: .redo, status: again.status, stdout: again.stdout, stderr: again.stderr) == .nothing)
    }

    private func runScript(_ argv: [String], tree: URL, work: URL) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = argv
        process.currentDirectoryURL = tree
        var environment = ProcessInfo.processInfo.environment
        environment["RV_TURNS_DIR"] = work.appendingPathComponent(".rv-turns").path
        environment["RV_TURNS_TREE"] = tree.path
        environment["RV_TURNS_WORKTREES"] = work.appendingPathComponent("worktrees").path
        environment["RV_TURNS_SEATS"] = work.appendingPathComponent("seats").path
        process.environment = environment
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let stdout = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let stderr = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, stdout, stderr)
    }
}
