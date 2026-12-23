import Foundation
import RVDomain
import RVHooks
import Testing

/// What the Codex, Hermes, OpenClaw and OpenCode 1 wrappers hand rv when the
/// agent uses a file tool: the names of the files and the folder the agent
/// is in, and nothing of what it writes. (`opencode-v2-plugin.test.mjs` has
/// OpenCode 2.)
@Suite struct AdapterFileToolTests {
    private static let patch = """
        *** Begin Patch
        *** Update File: src/a.py
        @@
        -old text
        +new text
          *** Add File: b.txt\u{20}
        +new line
        *** End Patch
        """
    private static let patchNames = """
        *** Begin Patch
        *** Update File: src/a.py
        *** Add File: b.txt
        *** End Patch
        """

    private struct Call: Equatable {
        var tool: String
        var args: [String: String]
        var cwd: String?
    }

    // MARK: Codex

    @Test func codex_sendsTheNamesInAPatchNotItsText() async throws {
        let asked = try await askedBy(.codex, [
            "hook_event_name": "PreToolUse", "tool_name": "apply_patch", "cwd": "/w", "session_id": "s1",
            "tool_input": ["command": Self.patch, "input": Self.patch, "workdir": "/w/x"],
        ])
        #expect(asked["session_id"] as? String == "s1")
        #expect(call(asked) == Call(
            tool: "apply_patch",
            args: ["command": Self.patchNames, "input": Self.patchNames, "workdir": "/w/x"], cwd: "/w"))
    }

    @Test func codex_sendsAShellCommandWhole() async throws {
        let command = "apply_patch <<'X'\n\(Self.patch)\nX"
        let asked = try await askedBy(
            .codex, ["hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": ["command": command]])
        #expect(call(asked) == Call(tool: "Bash", args: ["command": command]))
    }

    // MARK: Hermes

    @Test func hermes_sendsWhatEachToolOpens() async throws {
        let rows: [(String, [String: Any], [String: String])] = [
            ("read_file", ["path": "a.txt", "offset": 3], ["path": "a.txt"]),
            ("write_file", ["path": "a.txt", "content": "new text"], ["path": "a.txt"]),
            ("patch", ["path": "a.txt", "old_string": "old text", "new_string": "new text"], ["path": "a.txt"]),
            ("patch", ["mode": "patch", "patch": Self.patch], ["patch": Self.patchNames]),
            ("search_files", ["pattern": "KEY", "path": "src", "file_glob": "*.py"], [
                "pattern": "KEY", "path": "src", "file_glob": "*.py",
            ]),
            ("search_files", ["pattern": "KEY", "output_mode": "files_only"], ["pattern": "KEY", "output_mode": "files_only"]),
            ("search_files", ["pattern": "*.py", "target": "files"], ["target": "files", "pattern": "*.py"]),
            ("execute_code", ["code": "print(1)"], ["code": "print(1)"]),
        ]
        for (tool, args, sent) in rows {
            let asked = try await askedBy(.hermes, ["tool_name": tool, "args": args, "task_id": "t1"], folders: "/w")
            #expect(call(asked) == Call(tool: tool, args: sent, cwd: "/w/t1"), "\(tool) \(args)")
        }
    }

    /// Hermes says where a task is, since a `cd` in its terminal lasts. A
    /// `workdir` counts from there.
    @Test func hermes_followsTheTaskIntoItsFolder() async throws {
        func cwd(_ workdir: String?, folders: String?) async throws -> String? {
            let args = ["command": "ls"].merging(workdir.map { ["workdir": $0] } ?? [:]) { $1 }
            return call(try await askedBy(
                .hermes, ["tool_name": "terminal", "args": args, "task_id": "t1"], folders: folders)).cwd
        }
        #expect(try await cwd(nil, folders: "/w") == "/w/t1")
        #expect(try await cwd("sub", folders: "/w") == "/w/t1/sub")
        #expect(try await cwd("/abs", folders: "/w") == "/abs")
        // An older Hermes: the folder it runs in.
        #expect(try await cwd(nil, folders: nil)?.contains("rv-filetool-") == true)
    }

    // MARK: OpenClaw

    @Test func openClaw_sendsWhatEachToolOpens() async throws {
        let rows: [(String, [String: Any], [String: String])] = [
            ("read", ["path": "a.txt", "limit": 3], ["path": "a.txt"]),
            ("write", ["path": "a.txt", "content": "new text"], ["path": "a.txt"]),
            ("edit", ["file_path": "a.txt", "edits": [["oldText": "a", "newText": "b"]]], ["file_path": "a.txt"]),
            ("apply_patch", ["input": Self.patch], ["input": Self.patchNames]),
        ]
        for (tool, params, sent) in rows {
            let asked = try await askedBy(
                .openclaw, ["toolName": tool, "params": params, "agentId": "main"], folders: "/w")
            #expect(call(asked) == Call(tool: tool, args: sent, cwd: "/w/main"), "\(tool)")
        }
    }

    @Test func openClaw_sendsTheEnvironmentOfACommand() async throws {
        let asked = try await askedBy(
            .openclaw, ["toolName": "exec", "params": ["command": "ls", "env": ["A": "1"], "yieldMs": 5]], folders: "/w")
        let params = try #require(asked["params"] as? [String: Any])
        #expect(params["env"] as? [String: String] == ["A": "1"])
        #expect(params.keys.sorted() == ["command", "env"])
    }

    @Test func openClaw_startsInTheAgentsWorkspace() async throws {
        func cwd(_ workdir: String?, folders: String?) async throws -> String? {
            let params = ["command": "ls"].merging(workdir.map { ["workdir": $0] } ?? [:]) { $1 }
            return call(try await askedBy(
                .openclaw, ["toolName": "exec", "params": params, "agentId": "main"], folders: folders)).cwd
        }
        #expect(try await cwd(nil, folders: "/w") == "/w/main")
        #expect(try await cwd("sub", folders: "/w") == "/w/main/sub")
        #expect(try await cwd("/abs", folders: "/w") == "/abs")
        // An OpenClaw that can't say: the folder the gateway runs in.
        #expect(try await cwd(nil, folders: nil)?.contains("rv-filetool-") == true)
    }

    // MARK: OpenCode 1

    @Test func openCode_sendsWhatEachToolOpens() async throws {
        let rows: [(String, [String: Any], String, [String: String])] = [
            ("read", ["filePath": "a.txt", "limit": 3], "read", ["path": "a.txt"]),
            ("write", ["filePath": "a.txt", "content": "new text"], "write", ["path": "a.txt"]),
            ("edit", ["filePath": "a.txt", "oldString": "a", "newString": "b"], "edit", ["path": "a.txt"]),
            ("multiedit", ["filePath": "a.txt", "edits": []], "edit", ["path": "a.txt"]),
            // The stub keeps the last file it was asked about.
            ("apply_patch", ["patchText": Self.patch], "write", ["path": "b.txt"]),
            ("grep", ["pattern": "KEY", "path": "src", "include": "*.py"], "grep", [
                "pattern": "KEY", "path": "src", "include": "*.py",
            ]),
            ("glob", ["pattern": "*.py"], "glob", ["pattern": "*.py"]),
        ]
        for (tool, args, sentAs, sent) in rows {
            let asked = try await askedBy(.opencode, ["tool": tool, "args": args, "sessionID": "s1"], folders: "/w")
            #expect(call(asked) == Call(tool: sentAs, args: sent, cwd: "/w"), "\(tool)")
            #expect(asked["sessionID"] as? String == "s1")
        }
    }

    /// Its bash tool can start a command in another folder.
    @Test func openCode_startsInTheProjectOrTheFolderTheCallNames() async throws {
        func cwd(_ workdir: String?, folders: String?) async throws -> String? {
            let args = ["command": "ls"].merging(workdir.map { ["workdir": $0] } ?? [:]) { $1 }
            return call(try await askedBy(.opencode, ["tool": "bash", "args": args], folders: folders)).cwd
        }
        #expect(try await cwd(nil, folders: "/w") == "/w")
        #expect(try await cwd("sub", folders: "/w") == "/w/sub")
        #expect(try await cwd("/abs", folders: "/w") == "/abs")
        // An OpenCode that can't say: the folder it runs in.
        #expect(try await cwd(nil, folders: nil)?.contains("rv-filetool-") == true)
    }

    @Test(arguments: ["read", "write", "edit", "apply_patch", "grep", "glob"])
    func openCode_aStoppedFileIsNotOpened(tool: String) async throws {
        let event = #"{"tool":"\#(tool)","args":{"filePath":"x","path":"x","patchText":"*** Add File: x"}}"#
        #expect(try await run(.opencode, event, stopping: "not this file").output.contains(#""threw":"not this file""#))
        #expect(try await run(.opencode, event).output.contains(#""threw":null"#))
    }

    /// A tool that names no file still asks, and rv refuses the empty name.
    @Test func openCode_aNameThatIsNotTextReachesRvAsNoName() async throws {
        let asked = try await askedBy(.opencode, ["tool": "write", "args": ["filePath": 5]])
        #expect(call(asked).args == ["path": ""])
    }

    // MARK: All of them

    @Test(arguments: [
        (HookHost.codex, #"{"tool_name":"apply_patch","tool_input":{"command":"*** Add File: x"}}"#),
        (.hermes, #"{"tool_name":"write_file","args":{"path":"x"}}"#),
        (.openclaw, #"{"toolName":"write","params":{"path":"x"}}"#),
    ])
    func aStoppedFileIsNotWritten(host: HookHost, event: String) async throws {
        let run = try await run(host, event, stopping: "not this file")
        #expect(run.output.contains("not this file"))
        #expect(run.output.contains("block"))
    }

    /// A value that is not text is never dropped on the way: rv refuses it.
    @Test(arguments: [
        (HookHost.codex, #"{"tool_name":"apply_patch","tool_input":{"command":5}}"#),
        (.hermes, #"{"tool_name":"write_file","args":{"path":5}}"#),
        (.openclaw, #"{"toolName":"write","params":{"path":5}}"#),
    ])
    func aNameThatIsNotTextReachesRv(host: HookHost, event: String) async throws {
        let asked = try #require(try await run(host, event).asked, "rv was not asked")
        #expect(String(decoding: asked, as: UTF8.self).contains(#":5}"#) || String(decoding: asked, as: UTF8.self).contains(": 5}"))
    }

    // MARK: Running a wrapper

    private func call(_ asked: [String: Any]) -> Call {
        let args = asked["tool_input"] ?? asked["args"] ?? asked["params"]
        return Call(
            tool: (asked["tool_name"] ?? asked["toolName"] ?? asked["tool"]) as? String ?? "",
            args: args as? [String: String] ?? [:], cwd: asked["cwd"] as? String)
    }

    private func askedBy(_ host: HookHost, _ event: [String: Any], folders: String? = nil) async throws -> [String: Any] {
        let text = try #require(String(data: JSONSerialization.data(withJSONObject: event), encoding: .utf8))
        let asked = try #require(try await run(host, text, folders: folders).asked, "rv was not asked")
        return try #require(JSONSerialization.jsonObject(with: asked) as? [String: Any])
    }

    /// Runs the wrapper on one tool call against an rv that keeps what it is
    /// asked, and allows it or stops it for `reason`. `folders` is where the
    /// agent program says its tasks and agents work, one folder each.
    private func run(
        _ host: HookHost, _ event: String, stopping reason: String? = nil, folders: String? = nil
    ) async throws -> (asked: Data?, output: String) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-filetool-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let rv = root.appendingPathComponent("rv-stub").path
        let answer = reason.map { reason in
            host == .codex
                ? #"printf '{"decision":"block","reason":"\#(reason)"}'; exit 2"#
                : #"printf '{"decision":"deny","reason":"\#(reason)"}'; exit 1"#
        }
        try writeExecutableStub("#!/bin/sh\ncat > '\(root.path)/asked'\n\(answer ?? "exit 0")\n", toFile: rv)

        let source = try HostAdapterResources.load(for: host).rendered(rvPath: rv).guardingTestOwner()
        let wrapper = root.appendingPathComponent(
            host == .openclaw ? "index.js" : host == .opencode ? "wrapper.mjs" : "wrapper.py")
        try source.write(to: wrapper, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.currentDirectoryURL = root
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = root.path
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        let input = Pipe()
        switch host {
        case .hermes:
            try writeHermes(in: root, folders: folders)
            environment["PYTHONPATH"] = root.path
            process.arguments = ["python3", "-c", Self.hermesHarness, wrapper.path, event]
        case .openclaw:
            try writeOpenClaw(in: root)
            environment["RV_WORKSPACES"] = folders
            process.arguments = ["node", harness("harness-openclaw.mjs"), wrapper.path, event]
        case .opencode:
            environment["RV_PROJECT_FOLDER"] = folders
            process.arguments = ["node", harness("harness.mjs"), "opencode", wrapper.path, event]
        default:
            process.arguments = ["python3", "-I", "-S", wrapper.path]
        }
        process.environment = environment
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        try process.run()
        input.fileHandleForWriting.write(Data(event.utf8))
        try input.fileHandleForWriting.close()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationStatus == (host == .codex && reason != nil ? 2 : 0), "\(text)")
        return (FileManager.default.contents(atPath: root.path + "/asked"), text)
    }

    private func harness(_ name: String) -> String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/adapters/\(name)").path
    }

    /// Calls the hook the plugin registers, the way Hermes does.
    private static let hermesHarness = """
        import importlib.util, json, sys
        spec = importlib.util.spec_from_file_location("rv_guard_hermes", sys.argv[1])
        plugin = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(plugin)
        class Context:
            def register_hook(self, name, hook):
                self.hook = hook
        context = Context()
        plugin.register(context)
        event = json.loads(sys.argv[2])
        print(json.dumps(context.hook(tool_name=event.pop("tool_name"), args=event.pop("args"), **event)))
        """

    private func writeHermes(in root: URL, folders: String?) throws {
        guard let folders else { return }
        let tools = root.appendingPathComponent("tools", isDirectory: true)
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        try "".write(to: tools.appendingPathComponent("__init__.py"), atomically: true, encoding: .utf8)
        try "def _resolve_base_dir(task_id='default'):\n    return '\(folders)/' + task_id\n"
            .write(to: tools.appendingPathComponent("file_tools.py"), atomically: true, encoding: .utf8)
    }

    private func writeOpenClaw(in root: URL) throws {
        let package = root.appendingPathComponent("node_modules/openclaw", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try #"{"name":"openclaw","type":"module","exports":{"./plugin-sdk/plugin-entry":"./plugin-entry.js"}}"#
            .write(to: package.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try "export const definePluginEntry = (definition) => definition;\n"
            .write(to: package.appendingPathComponent("plugin-entry.js"), atomically: true, encoding: .utf8)
        try #"{"type":"module"}"#
            .write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
    }
}
