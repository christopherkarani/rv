import Foundation
import RVDomain
import Testing
@testable import RVIsolation

/// rv term's view of what an agent did in the box: a fixed read-only script
/// turns the agent's own session log into short rows (``BoxStepsWire``).
@Suite("Box steps wire")
struct BoxStepsWireTests {
    static let scriptFile = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Packages/rv-microvm/image/guest-init/rv-box-steps.py")

    static let python: String? = ["/usr/bin/python3", "/usr/local/bin/python3", "/opt/homebrew/bin/python3"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    @Test func theScriptRvSendsIsTheGuestScript() throws {
        let file = try String(contentsOf: Self.scriptFile, encoding: .utf8)
        #expect(BoxStepsWire.script == file)
        #expect(BoxStepsWire.guestArguments == ["/usr/bin/python3", "-I", "-c", BoxStepsWire.script])
    }

    @Test func theScriptOnlyReads() {
        for word in ["os.remove", "os.unlink", "rmtree", "open(full, \"w", "open(full, \"a", "subprocess", "socket", "urllib"] {
            #expect(BoxStepsWire.script.contains(word) == false, "\(word)")
        }
    }

    @Test func logsAreOnlyAgentSessionLogs() throws {
        let claude = try #require(BoxStepsLog(".claude/projects/-rv-project-tree/0b1c.jsonl"))
        #expect(claude.agent == .claude)
        #expect(claude.seat == nil)
        let codex = try #require(BoxStepsLog(".codex/sessions/2026/12/19/rollout-2026-12-19T11-00-00-abc.jsonl"))
        #expect(codex.agent == .codex)
        let pi = try #require(BoxStepsLog(".rv-seats/pi-1/.pi/agent/sessions/--rv-project-tree--/a_b.jsonl"))
        #expect(pi.agent == .pi)
        #expect(pi.seat == "pi-1")
        for bad in [
            "/home/rv/.claude/projects/a/b.jsonl", ".claude/projects/../b.jsonl", ".claude/projects/a/../../x.jsonl",
            ".claude/projects/a/b.json", ".claude/settings.json", ".ssh/id_rsa", ".codex/sessions/26/12/19/rollout-a.jsonl",
            ".codex/sessions/2026/12/19/other.jsonl", ".claude/projects/a b/c.jsonl", ".rv-seats/../.claude/projects/a/b.jsonl",
            ".claude/projects/a/b.jsonl\n", "",
        ] {
            #expect(BoxStepsLog(bad) == nil, "\(bad)")
        }
    }

    @Test func requestsReadBackOnlyAsTheirTypes() throws {
        #expect(BoxTurnCall.requested("steps", words: []) == BoxTurnCall.steps)
        let log = try #require(BoxStepsLog(".pi/agent/sessions/x/y.jsonl"))
        let offset = try #require(BoxStepsOffset(1024))
        let call = BoxTurnCall.steps(log, from: offset)
        #expect(BoxTurnCall.requested("steps", words: call.words) == call)
        #expect(call.guestArguments(seat: nil) == BoxStepsWire.guestArguments + [".pi/agent/sessions/x/y.jsonl", "1024"])
        #expect(BoxTurnCall.requested("steps", words: [".pi/agent/sessions/x/y.jsonl", "01"]) == nil)
        #expect(BoxTurnCall.requested("steps", words: [".pi/agent/sessions/x/y.jsonl", "-1"]) == nil)
        #expect(BoxTurnCall.requested("steps", words: [".ssh/config", "0"]) == nil)
        #expect(BoxTurnCall.requested("steps", words: [".pi/agent/sessions/x/y.jsonl"]) == nil)
        let request = BoxAttachRequest.turn(project: "/p", call: call)
        #expect(request.turnTarget?.call == call)
    }

    @Test func answersAreReadAsUntrustedText() throws {
        let listed = BoxStepsAnswer.parse(
            "file\t10\t1797679336\t.claude/projects/a/b.jsonl\nfile\t9\t1\t.ssh/id_rsa\nfile\tx\t1\t.pi/agent/sessions/a/b.jsonl\n",
            read: false)
        guard case .listed(let logs) = listed else { Issue.record("not a listing"); return }
        #expect(logs.map(\.log.path) == [".claude/projects/a/b.jsonl"])
        #expect(logs.first?.bytes == 10)

        let read = BoxStepsAnswer.parse(
            "chunk\t300\t900\nrow\t{\"k\":\"run\"}\nrow\tnot json\nrow\t{" + String(repeating: "x", count: 3000) + "}\n",
            read: true)
        #expect(read == .read(next: 300, size: 900, rows: ["{\"k\":\"run\"}"]))
        #expect(BoxStepsAnswer.parse("row\t{}\n", read: true) == nil, "no chunk line")
    }

    @Test(.enabled(if: python != nil)) func theScriptTurnsEachAgentsLogIntoRows() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rv-steps-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let logs: [(String, [String])] = [
            (".claude/projects/-rv-project-tree/a.jsonl", [
                #"{"type":"user","message":{"role":"user","content":"add a login form\nplease"},"timestamp":"2026-12-19T11:00:00.000Z"}"#,
                #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"npm test"}}]},"timestamp":"2026-12-19T11:00:01.000Z"}"#,
                #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","is_error":true,"content":"Exit code 1\nall the output"}]},"timestamp":"2026-12-19T11:00:04.000Z"}"#,
                #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t2","name":"Edit","input":{"file_path":"src/a.ts","old_string":"a\nb","new_string":"a\nB\nc"}}]},"timestamp":"2026-12-19T11:00:05.000Z"}"#,
                #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t3","name":"Bash","input":{"command":"TOKEN=abcdefgh12345678 ./deploy"}}]},"timestamp":"2026-12-19T11:00:06.000Z"}"#,
                #"{"type":"assistant","message":{"content":[{"type":"text","text":"Done.\nDetails."}]},"timestamp":"2026-12-19T11:00:07.000Z"}"#,
                #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t4","name":"Bash","input":{"command":"curl -H \"X-Api-Key: c2VjcmV0dG9rZW4xMjM0NQ==\" a.dev password=hunter2hunter:tail API_KEY=c2VjcmV0dG9rZW4xMjM0NQ== PORT=8080"}}]},"timestamp":"2026-12-19T11:00:08.000Z"}"#,
                #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t5","name":"Bash","input":{"command":"curl -d '{\"password\": \"hunter2hunter2\",\"user\":\"bob\"}' -d \"{\\\"api_key\\\":\\\"hunter2hunter2\\\"}\" -H 'Authorization: Bearer hunter2hunter2' a.dev"}}]},"timestamp":"2026-12-19T11:00:09.000Z"}"#,
                #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t6","name":"Bash","input":{"command":"PASSWORD=\"hunter2 hunter2 hunter2\" ./x --password hunter2hunter2 postgres://u:hunter2@h/db"}}]},"timestamp":"2026-12-19T11:00:10.000Z"}"#,
                #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t7","name":"Bash","input":{"command":"grep -rn token src/ && git clone https://a.dev:8080/a@b --key-file server.pem"}}]},"timestamp":"2026-12-19T11:00:11.000Z"}"#,
                #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t8","name":"Bash","input":{"command":"curl -u bob:hunter2hunter2 -H 'Authorization: hunter2hunter2' -d '{\"password\":\"abc\\\"hunter2hunter2\"}' && TOKEN=$'hunter2hunter2' ./x --apikey hunter2hunter2 && docker run -u 1000:1000 i; git push -u origin HEAD:refs/heads/x"}}]},"timestamp":"2026-12-19T11:00:12.000Z"}"#,
                // A whole file in one command: masking it all took minutes.
                #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t9","name":"Bash","input":{"command":"-"# + String(repeating: "a-", count: 60_000)
                    + #""}}]},"timestamp":"2026-12-19T11:00:13.000Z"}"#,
            ]),
            (".codex/sessions/2026/12/19/rollout-2026-12-19T11-00-00-a.jsonl", [
                #"{"timestamp":"2026-12-19T11:00:00.000Z","type":"event_msg","payload":{"type":"user_message","message":"fix CI"}}"#,
                #"{"timestamp":"2026-12-19T11:00:01.000Z","type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{\"cmd\":\"npm test\"}","call_id":"c1"}}"#,
                #"{"timestamp":"2026-12-19T11:00:03.000Z","type":"response_item","payload":{"type":"function_call_output","call_id":"c1","output":"Wall time: 2.0 seconds\nProcess exited with code 0\nOutput: ok"}}"#,
                #"{"timestamp":"2026-12-19T11:00:04.000Z","type":"response_item","payload":{"type":"custom_tool_call","name":"apply_patch","call_id":"c2","input":"*** Begin Patch\n*** Update File: a.js\n@@\n-x\n+y\n+z\n*** End Patch"}}"#,
            ]),
            (".pi/agent/sessions/--rv-project-tree--/a.jsonl", [
                #"{"type":"message","id":"1","parentId":null,"timestamp":"2026-12-19T11:00:00.000Z","message":{"role":"user","content":[{"type":"text","text":"wire the API"}],"timestamp":1797678000000}}"#,
                #"{"type":"message","id":"2","parentId":"1","timestamp":"2026-12-19T11:00:01.000Z","message":{"role":"assistant","content":[{"type":"toolCall","id":"p1","name":"bash","arguments":{"command":"npm run build"}}],"timestamp":1797678001000}}"#,
                #"{"type":"message","id":"3","parentId":"2","timestamp":"2026-12-19T11:00:05.000Z","message":{"role":"toolResult","toolCallId":"p1","toolName":"bash","content":[{"type":"text","text":"Command exited with code 2"}],"isError":true,"timestamp":1797678005000,"durationMs":3900}}"#,
            ]),
        ]
        for (path, lines) in logs {
            let url = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
        let listing = BoxStepsAnswer.parse(try run([], home: home), read: false)
        guard case .listed(let listed) = try #require(listing) else {
            Issue.record("not a listing")
            return
        }
        #expect(Set(listed.map(\.log.path)) == Set(logs.map(\.0)))

        let zero = try #require(BoxStepsOffset(0))
        func words(_ path: String) throws -> [String] {
            let log = try #require(BoxStepsLog(path))
            return BoxTurnCall.steps(log, from: zero).words
        }
        func rows(_ path: String) throws -> [[String: Any]] {
            let answer = BoxStepsAnswer.parse(try run(try words(path), home: home), read: true)
            guard case .read(let next, let size, let rows) = try #require(answer) else { return [] }
            #expect(next == size)
            return rows.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        }
        let claude = try rows(logs[0].0)
        #expect(claude.map { $0["k"] as? String } == ["prompt", "run", "done", "edit", "run", "said", "run", "run", "run", "run", "run", "run"])
        #expect(claude[0]["s"] as? String == "add a login form")
        #expect(claude[2]["ok"] as? Bool == false)
        #expect(claude[2]["x"] as? Int == 1)
        #expect(claude[2]["ms"] as? Int == 3000)
        #expect(claude[3]["a"] as? Int == 2)
        #expect(claude[3]["r"] as? Int == 1)
        #expect(claude[4]["s"] as? String == "TOKEN=••• ./deploy", "secret-shaped values are masked")
        #expect(claude[5]["s"] as? String == "Done.")
        // The name stays, the whole value goes, "=" and ":" inside it too.
        #expect(claude[6]["s"] as? String == "curl -H \"X-Api-Key:•••\" a.dev password=••• API_KEY=••• PORT=8080")
        // JSON, quoted values, flags, headers and URLs are the same secret in other spellings.
        #expect(claude[7]["s"] as? String
            == #"curl -d '{"password":•••","user":"bob"}' -d "{\"api_key\":•••"}" -H 'Authorization: Bearer •••' a.dev"#)
        #expect(claude[8]["s"] as? String == #"PASSWORD=•••" ./x --password ••• postgres://u:•••@h/db"#)
        #expect(claude[9]["s"] as? String
            == "grep -rn token src/ && git clone https://a.dev:8080/a@b --key-file server.pem", "ordinary words stay")
        #expect(claude[10]["s"] as? String
            == #"curl -u bob:••• -H 'Authorization: •••' -d '{"password":•••"}' && TOKEN=•••' ./x --apikey ••• && docker run -u 1000:1000 i; git push -u origin HEAD:refs/heads/x"#)
        #expect((claude[11]["s"] as? String)?.count == 240)
        let raw = try run(try words(logs[0].0), home: home)
        #expect(raw.contains("all the output") == false, "no command output leaves the box")

        let codex = try rows(logs[1].0)
        #expect(codex.map { $0["k"] as? String } == ["prompt", "run", "done", "edit"])
        #expect(codex[2]["x"] as? Int == 0)
        #expect(codex[2]["ms"] as? Int == 2000)
        #expect(codex[3]["s"] as? String == "a.js")

        let pi = try rows(logs[2].0)
        #expect(pi.map { $0["k"] as? String } == ["prompt", "run", "done"])
        #expect(pi[2]["x"] as? Int == 2)
        #expect(pi[2]["ms"] as? Int == 3900)

        // A partial last line waits for the next read.
        let url = home.appendingPathComponent(logs[2].0)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"type":"message","message":{"role":"user""#.utf8))
        try handle.close()
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = try #require(attributes[.size] as? Int)
        let again = BoxStepsAnswer.parse(try run(try words(logs[2].0), home: home), read: true)
        guard case .read(let next, _, _) = try #require(again) else { return }
        #expect(next < size)
    }

    /// The holder reads every couple of seconds: a Codex turn's model line
    /// and its token rows often come in different reads.
    @Test(.enabled(if: python != nil)) func aCodexModelReadBeforeItsTokenRowsStillCountsForThem() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rv-steps-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let log = try #require(BoxStepsLog(".codex/sessions/2026/12/19/rollout-2026-12-19T11-00-00-a.jsonl"))
        let url = home.appendingPathComponent(log.path)
        let steps = home.appendingPathComponent("steps/0123abcd")
        for folder in [url.deletingLastPathComponent(), steps] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let turn = #"{"timestamp":"2026-12-19T11:00:00.000Z","type":"turn_context","payload":{"model":"gpt-5.2-codex"}}"# + "\n"
        let tokens = #"{"timestamp":"2026-12-19T11:00:05.000Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1000,"cached_input_tokens":800,"output_tokens":50},"total_token_usage":{"total_tokens":1050}}}}"# + "\n"
        var mirrored: [String] = []
        for (from, text) in [(0, turn), (turn.utf8.count, turn + tokens)] {
            try text.write(to: url, atomically: true, encoding: .utf8)
            let words = BoxTurnCall.steps(log, from: try #require(BoxStepsOffset(from))).words
            guard case .read(_, _, let rows) = try #require(BoxStepsAnswer.parse(try run(words, home: home), read: true))
            else { return }
            mirrored += rows
        }
        try (mirrored.joined(separator: "\n") + "\n").write(
            to: steps.appendingPathComponent(BoxStepsRecord.fileName(log)), atomically: true, encoding: .utf8)
        let samples = SpendMirror(stateRoot: home.path).samples()
        #expect(samples.count == 1, "the model's own row counts no call")
        #expect(samples.first?.model == "gpt-5.2-codex")
    }

    private func run(_ words: [String], home: URL) throws -> String {
        let process = Process()
        let python = try #require(Self.python)
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = Array(BoxStepsWire.guestArguments.dropFirst()) + words
        process.environment = ["RV_STEPS_HOME": home.path]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
