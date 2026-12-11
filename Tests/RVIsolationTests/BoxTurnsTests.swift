import Foundation
import Testing
@testable import RVIsolation

/// `rv undo` in a box: the wire to the holder, the end-of-turn hooks in
/// the box home, finding the open box, reading the guest's answer, and the
/// guest script itself (real git, when the machine has git and flock).
@Suite("Box turns (rv undo in the box)")
struct BoxTurnsTests {
    // MARK: wire

    @Test func theMacMayAskForListUndoAndNowOnly() {
        #expect(BoxTurnVerb.requested("list") == .list)
        #expect(BoxTurnVerb.requested("undo") == .undo)
        #expect(BoxTurnVerb.requested("now") == .now)
        #expect(BoxTurnVerb.requested("mark") == nil)
        #expect(BoxTurnVerb.now.guestArguments == ["/usr/local/bin/rv-box-turns", "now"])
        #expect(BoxTurnVerb.now.guestArguments(seat: "codex-1") == ["/usr/local/bin/rv-box-turns", "--seat", "codex-1", "now"])
        let request = BoxAttachRequest.turn(project: "/p", verb: .now, seat: "codex-1")
        #expect(request.turnTarget?.verb == .now && request.turnTarget?.seat == "codex-1")
        #expect(BoxTurnVerb.requested("start") == nil)
        #expect(BoxTurnVerb.requested("checkpoint") == nil)
        #expect(BoxTurnVerb.requested(nil) == nil)
        #expect(BoxTurnVerb.undo.guestArguments == ["/usr/local/bin/rv-box-turns", "undo"])
        #expect(BoxTurnVerb.start.guestArguments == ["/usr/local/bin/rv-box-turns", "checkpoint", "start"])
    }

    /// Each seat keeps its own turns: a joining seat travels as
    /// `<verb>@<seat>` (a holder from before seats refuses it rather than
    /// rewind the main seat) and reaches the guest as `--seat`.
    @Test func aJoiningSeatsTurnsAreItsOwn() throws {
        let request = BoxAttachRequest.turn(project: "/p", verb: .undo, seat: "codex-1")
        #expect(request.turn == "undo@codex-1")
        let decoded = try JSONDecoder().decode(BoxAttachRequest.self, from: JSONEncoder().encode(request))
        #expect(decoded.turnTarget?.verb == .undo)
        #expect(decoded.turnTarget?.seat == "codex-1")
        #expect(BoxAttachRequest.turn(project: "/p", verb: .list).turnTarget?.seat == nil)
        var bad = request
        bad.turn = "undo@../x"
        #expect(bad.turnTarget == nil)
        bad.turn = "start@codex-1"
        #expect(bad.turnTarget == nil)
        #expect(BoxTurnVerb.undo.guestArguments(seat: "codex-1") == ["/usr/local/bin/rv-box-turns", "--seat", "codex-1", "undo"])
        #expect(BoxTurnVerb.list.guestArguments(seat: nil) == ["/usr/local/bin/rv-box-turns", "list"])
        #expect(BoxTurnVerb.start.guestArguments(seat: "codex-1") == ["/usr/local/bin/rv-box-turns", "checkpoint", "start"])
        #expect(BoxAttachRequest.turnSeat("rv/codex-1") == .success("codex-1"))
        #expect(BoxAttachRequest.turnSeat("codex-1") == .success("codex-1"))
        #expect(BoxAttachRequest.turnSeat("main") == .success(nil))
        #expect(BoxAttachRequest.turnSeat(nil) == .success(nil))
        #expect(BoxAttachRequest.turnSeat("rv/../x") == .failure(.init(raw: "rv/../x")))
        let id = try #require(BoxProjectIdentity.id(forCanonicalProject: "/Users/ada/app"))
        #expect(BoxTurns.helperArguments(helper: "/h", id: id, project: "/Users/ada/app", verb: .list, seat: "codex-1")
            == ["/h", "turn", "--box-id", id.rawValue, "--workspace", "/Users/ada/app", "--seat", "codex-1", "list"])
    }

    @Test func aTurnRequestIsSchemaTwoAndCarriesNoCommand() throws {
        let request = BoxAttachRequest.turn(project: "/Users/ada/app", verb: .undo)
        #expect(request.schema == 2)
        #expect(request.command.isEmpty && request.environment.isEmpty && request.homeStage == nil)
        let decoded = try JSONDecoder().decode(BoxAttachRequest.self, from: JSONEncoder().encode(request))
        #expect(decoded.turnVerb == .undo)
        // A holder from before turns reads schema 2 and refuses it.
        #expect(decoded.schema != 1)
    }

    @Test func onlyAWellFormedTurnRequestHasAVerb() throws {
        var request = BoxAttachRequest.turn(project: "/p", verb: .list)
        request.turn = "start"
        #expect(request.turnVerb == nil)
        request = BoxAttachRequest.turn(project: "/p", verb: .undo)
        request.command = ["/bin/sh"]
        #expect(request.turnVerb == nil)
        request = BoxAttachRequest.turn(project: "/p", verb: .undo)
        request.schema = 1
        #expect(request.turnVerb == nil)
        // An agent run's JSON from an older rv has no turn field.
        let agent = BoxAttachRequest(
            project: "/p", image: "i", agent: "claude", command: ["/usr/local/bin/claude"], environment: [],
            terminal: true, relayPorts: [], publishPorts: [])
        let json = String(decoding: try JSONEncoder().encode(agent), as: UTF8.self)
        #expect(json.contains("\"turn\"") == false)
        #expect(agent.turnVerb == nil)
    }

    // MARK: hooks

    @Test func claudeGetsStopSessionStartAndPromptHooksOnce_besideTheUsersOwn() throws {
        let user: [String: Any] = ["hooks": [
            "Stop": [["hooks": [["type": "command", "command": "say done"]]]],
            "UserPromptSubmit": [["hooks": [["type": "command", "command": "say go"]]]],
        ]]
        let once = BoxTurnHooks.claude(user)
        let twice = BoxTurnHooks.claude(once)
        let stop = try #require((twice["hooks"] as? [String: Any])?["Stop"] as? [[String: Any]])
        let commands = stop.flatMap { ($0["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String } }
        #expect(commands == ["say done", BoxTurnVerb.hookCommand])
        let start = try #require((twice["hooks"] as? [String: Any])?["SessionStart"] as? [[String: Any]])
        #expect(start.count == 1)
        let prompt = try #require((twice["hooks"] as? [String: Any])?["UserPromptSubmit"] as? [[String: Any]])
        let promptHooks = prompt.flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
        #expect(promptHooks.compactMap { $0["command"] as? String } == ["say go", BoxTurnVerb.busyHookCommand])
        #expect(promptHooks.last?["timeout"] as? Int == 10)
        #expect(BoxTurnVerb.busyHookCommand
            == "[ ! -x /usr/local/bin/rv-box-turns ] || /usr/local/bin/rv-box-turns mark busy 2>/dev/null || true")
        #expect(BoxTurnVerb.hookCommand.hasPrefix("[ ! -x /usr/local/bin/rv-box-turns ] ||"))
    }

    @Test func codexNotifyLeadsTheConfig_andReplacesACopiedOne() {
        let text = """
            model = "gpt-5"
            notify = [
              "/Users/ada/bin/ping",
              "x",
            ]
            [tui]
            notify = true
            """
        let out = BoxTurnHooks.codex(text + "\n")
        let lines = out.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines.first == BoxTurnHooks.codexNotifyLine)
        #expect(out.contains("/Users/ada/bin/ping") == false)
        #expect(out.contains("[tui]\nnotify = true\n"))
        #expect(out.contains("model = \"gpt-5\""))
        #expect(lines.filter { $0.hasPrefix("notify = [") }.count == 1)
        #expect(BoxTurnHooks.codex(out) == out)
        #expect(BoxTurnHooks.codex("") == BoxTurnHooks.codexNotifyLine + "\n")
        #expect(BoxTurnHooks.codexNotifyLine.hasPrefix("notify = [\"/bin/sh\", \"-c\", \"[ ! -x /usr/local/bin/rv-box-turns ]"))
    }

    /// A multi-line array's `[` line is no table header: a later top-level
    /// `notify` is still dropped, and a `]` inside a string ends nothing.
    @Test func codexNotifyFindsOnlyRealTableHeaders() {
        let text = """
            matrix = [
              ["a", "b"],
            ]
            notify = ["/Users/ada/bin/ping", "x]",
              "y"]
            [tui]
            notify = true
            """
        let out = BoxTurnHooks.codex(text + "\n")
        let lines = out.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines.first == BoxTurnHooks.codexNotifyLine)
        #expect(out.contains("/Users/ada/bin/ping") == false)
        #expect(out.contains("\"y\"") == false)
        #expect(out.contains("matrix = [\n  [\"a\", \"b\"],\n]\n"))
        #expect(out.contains("[tui]\nnotify = true\n"))
        #expect(BoxTurnHooks.codex(out) == out)
    }

    @Test func theLaunchPlanCarriesTheHooksOverTheModeFiles() throws {
        let claude = BoxAgentLaunchPlan.plan(
            BoxAgentLaunchPlanTests.input(.claude, login: nil, lease: [:]),
            source: BoxAgentLaunchPlanTests.source([".claude/settings.json": #"{"model":"opus"}"#]))
        let settings = try #require(BoxAgentLaunchPlanTests.json(claude.home.file(".claude/settings.json")))
        #expect(settings["skipDangerousModePermissionPrompt"] as? Bool == true)
        #expect(settings["model"] as? String == "opus")
        #expect((settings["hooks"] as? [String: Any])?["Stop"] != nil)
        #expect(claude.home.file(".claude/settings.json")?.rvOwned == true)

        let codex = BoxAgentLaunchPlan.plan(
            BoxAgentLaunchPlanTests.input(.codex, login: nil, lease: [:]), source: BoxAgentLaunchPlanTests.source())
        let config = String(decoding: try #require(codex.home.file(".codex/config.toml")).contents, as: UTF8.self)
        #expect(config.hasPrefix(BoxTurnHooks.codexNotifyLine + "\n"))
        // Codex has no prompt hook: busy and idle come from checkpoints.
        #expect(config.contains("mark busy") == false)
        #expect(config.hasSuffix("[projects.\"/Users/ada/app\"]\ntrust_level = \"trusted\"\n"))

        let agy = BoxAgentLaunchPlan.plan(
            BoxAgentLaunchPlanTests.input(.agy, login: nil, lease: [:]), source: BoxAgentLaunchPlanTests.source())
        #expect(agy.home.files.contains { $0.contents.range(of: Data("rv-box-turns".utf8)) != nil } == false)
    }

    // MARK: finding the open box

    @Test func theNearestFolderWithAHolderIsTheBox() throws {
        let id = try #require(BoxProjectIdentity.id(forCanonicalProject: "/Users/ada/app"))
        let socket = BoxHolderPaths.socket(uid: 501, project: id)
        let found = BoxTurns.target(canonicalWorkingDirectory: "/Users/ada/app/src/x/", uid: 501) { $0 == socket }
        #expect(found?.project == "/Users/ada/app")
        #expect(found?.id == id)
        #expect(BoxTurns.target(canonicalWorkingDirectory: "/Users/ada/app", uid: 502) { $0 == socket } == nil)
        #expect(BoxTurns.target(canonicalWorkingDirectory: "/Users/ada", uid: 501) { $0 == socket } == nil)
        #expect(BoxTurns.target(canonicalWorkingDirectory: "relative", uid: 501) { _ in true } == nil)
        #expect(BoxTurns.helperArguments(helper: "/opt/rv/rv-microvm", id: id, project: "/Users/ada/app", verb: .undo)
            == ["/opt/rv/rv-microvm", "turn", "--box-id", id.rawValue, "--workspace", "/Users/ada/app", "undo"])
    }

    // MARK: the guest's answer

    @Test func aListReadsNewestFirst() {
        let out = "turn\t1\t1800000000\tturn\t4\tsrc/a.swift, src/b.swift, README\nturn\t2\t1799999000\tstart\t0\t\n"
        guard case .listed(let turns) = BoxTurns.outcome(verb: .list, status: 0, stdout: out, stderr: "") else {
            Issue.record("a list")
            return
        }
        #expect(turns.count == 2)
        #expect(turns[0] == BoxTurn(
            number: 1, recordedAt: Date(timeIntervalSince1970: 1_800_000_000), kind: .turn, files: 4,
            names: ["src/a.swift", "src/b.swift", "README"]))
        #expect(turns[1].kind == .start && turns[1].names.isEmpty)
        #expect(BoxTurns.outcome(verb: .list, status: 0, stdout: "", stderr: "") == .listed([]))
    }

    @Test func anUndoReadsWhatWasRewoundAndSetAside() {
        let out = "aside\t2\nundone\t1800000000\tturn\t1\tsrc/c.txt\n"
        #expect(BoxTurns.outcome(verb: .undo, status: 0, stdout: out, stderr: "") == .undone(
            BoxTurn(number: 1, recordedAt: Date(timeIntervalSince1970: 1_800_000_000), kind: .turn, files: 1, names: ["src/c.txt"]),
            setAside: 2))
        #expect(BoxTurns.outcome(verb: .undo, status: 3, stdout: "nothing\n", stderr: "") == .nothing)
        #expect(BoxTurns.outcome(verb: .undo, status: 69, stdout: "", stderr: "") == .notRunning)
    }

    @Test func logReadsEveryBusyAndIdleMark() {
        #expect(BoxTurns.marks(status: 0, stdout: "mark\tbusy\t1800000000\nmark\tidle\t1800000060\n")
            == [BoxTurnMark(busy: true, at: Date(timeIntervalSince1970: 1_800_000_000)),
                BoxTurnMark(busy: false, at: Date(timeIntervalSince1970: 1_800_000_060))])
        #expect(BoxTurns.marks(status: 0, stdout: "") == [])
        #expect(BoxTurns.marks(status: 0, stdout: "mark\tmaybe\t1\n") == nil)
        #expect(BoxTurns.marks(status: 0, stdout: "mark\tbusy\t-4\n") == nil)
        #expect(BoxTurns.marks(status: 1, stdout: "") == nil)
        #expect(BoxTurnVerb.log.guestArguments == [BoxTurnVerb.guestPath, "log"])
    }

    @Test func nowReadsBusyIdleAndWhatChanged() {
        #expect(BoxTurns.now(status: 0, stdout: "now\tbusy\t1800000000\t5\tsrc/a.swift, src/b.swift, README\n")
            == BoxTurnNow(state: .busy, since: Date(timeIntervalSince1970: 1_800_000_000), files: 5,
                          names: ["src/a.swift", "src/b.swift", "README"]))
        #expect(BoxTurns.now(status: 0, stdout: "now\tidle\t1800000000\t0\t\n")
            == BoxTurnNow(state: .idle, since: Date(timeIntervalSince1970: 1_800_000_000), files: 0, names: []))
        #expect(BoxTurns.now(status: 0, stdout: "now\tunknown\t\t2\ta, b\n")
            == BoxTurnNow(state: .unknown, since: nil, files: 2, names: ["a", "b"]))
    }

    /// Fail closed: a `now` answer that does not read is no answer.
    @Test func nowRefusesAnythingElse() {
        for (status, out) in [
            (Int32(0), ""), (0, "now\tbusy\t1\t0\t\nnow\tbusy\t1\t0\t\n"), (1, "now\tbusy\t1\t0\t\n"),
            (69, ""), (0, "now\tbusy\t\t0\t\n"), (0, "now\tunknown\t5\t0\t\n"), (0, "now\tasleep\t1\t0\t\n"),
            (0, "now\tidle\t-1\t0\t\n"), (0, "now\tidle\t1\t-2\t\n"), (0, "now\tidle\t1\tmany\t\n"),
            (0, "now\tidle\t1\t0\n"), (0, "turn\t1\t1\tturn\t1\tx\n"), (0, "now\tidle\t1\t1\ta, b\n"),
            (0, "now\tidle\t1\t9\ta, b, c, d\n"),
            (0, "now\tidle\t1\t1\t" + String(repeating: "x", count: 513) + "\n"),
        ] {
            #expect(BoxTurns.now(status: status, stdout: out) == nil, "\(status) \(out.debugDescription)")
        }
        #expect(BoxTurns.outcome(verb: .now, status: 0, stdout: "now\tidle\t1\t0\t\n", stderr: "")
            == .failed("the box's turn record answered 0"))
    }

    /// Fail closed: nothing reads as success the guest did not report.
    @Test func anythingElseIsAFailure() {
        func failed(_ verb: BoxTurnVerb, _ status: Int32, _ out: String, _ err: String = "") -> Bool {
            if case .failed = BoxTurns.outcome(verb: verb, status: status, stdout: out, stderr: err) { return true }
            return false
        }
        #expect(failed(.undo, 0, ""))
        #expect(failed(.undo, 0, "undone\tsoon\tturn\t1\tx\n"))
        #expect(failed(.undo, 0, "undone\t1\tturn\t1\tx\nundone\t1\tturn\t1\tx\n"))
        #expect(failed(.undo, 1, "", "rv-box-turns: cannot read the project tree"))
        #expect(failed(.undo, 125, ""))
        #expect(failed(.list, 0, "turn\t2\t1\tturn\t1\tx\n"))
        #expect(failed(.list, 0, "turn\t1\t1\tturn\t-1\tx\n"))
        #expect(failed(.list, 0, String(repeating: "turn\t1\t1\tturn\t1\tx\n", count: 65)))
        #expect(failed(.list, 3, ""))
        #expect(BoxTurns.outcome(verb: .undo, status: 1, stdout: "", stderr: "a\nrv-box-turns: no project tree\n")
            == .failed("rv-box-turns: no project tree"))
    }

    @Test func theHelperRunReadsBothStreamsAndTheStatus() throws {
        let ran = try #require(BoxTurnHelper.run(["/bin/sh", "-c", "echo out; echo err >&2; exit 3"]))
        #expect(ran.status == 3 && ran.stdout == "out\n" && ran.stderr == "err\n")
        #expect(BoxTurnHelper.run(["/nonexistent/rv-microvm"]) == nil)
        #expect(BoxTurnHelper.run([]) == nil)
    }

    // MARK: the guest script

    @Test func theGuestScriptPassesItsTests() throws {
        let here = URL(fileURLWithPath: #filePath)
        let script = here.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Packages/rv-microvm/image/guest-init/turns-test.sh").path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "\(output)")
        #expect(output.contains("all passed") || output.contains("skip:"), "\(output)")
    }
}
